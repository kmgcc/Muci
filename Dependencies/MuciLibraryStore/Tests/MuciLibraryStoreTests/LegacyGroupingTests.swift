import Foundation
import GRDB
import Testing
@testable import MuciLibraryStore

/// D9: v1 `LibraryNormalization.buildAlbumGrouping` rules, ported for the
/// migration, and the album each migrated track lands in.
@Suite struct LegacyGroupingTests {
    typealias T = LegacyGroupingTrack

    func keys(_ tracks: [T]) -> [String: String] {
        LegacyGrouping.build(tracks).reduce(into: [:]) { result, group in
            for id in group.trackIDs { result[id] = group.key }
        }
    }

    @Test func sameTitleSplitsByAlbumArtist() {
        let result = keys([
            T(id: "1", album: "Greatest Hits", albumArtist: "Queen", artist: "Queen"),
            T(id: "2", album: "greatest hits", albumArtist: "Queen", artist: "Queen"),
            T(id: "3", album: "Greatest Hits", albumArtist: "ABBA", artist: "ABBA"),
            // No album artist: follows its track artist's cluster.
            T(id: "4", album: "Greatest Hits", artist: "ABBA feat. Someone"),
        ])
        #expect(result["1"] == "greatest hits•albumartist:queen")
        #expect(result["2"] == "greatest hits•albumartist:queen")
        #expect(result["3"] == "greatest hits•albumartist:abba")
        #expect(result["4"] == "greatest hits•albumartist:abba")
    }

    @Test func compilationStaysOneAlbum() {
        let result = keys([
            T(id: "1", album: "Now 1", albumArtist: "A", artist: "A", embeddedCompilation: true),
            T(id: "2", album: "Now 1", albumArtist: "B", artist: "B"),
        ])
        #expect(result["1"] == "now 1")
        #expect(result["2"] == "now 1")
    }

    @Test func musicBrainzReleaseWinsOnlyWithFullCoverage() {
        let full = keys([
            T(id: "1", album: "Live", artist: "X", musicBrainzReleaseID: "m1"),
            T(id: "2", album: "Live", artist: "X", musicBrainzReleaseID: "m1"),
            T(id: "3", album: "Live", artist: "X", musicBrainzReleaseID: "m2"),
            T(id: "4", album: "Live", artist: "X", musicBrainzReleaseID: "m2"),
        ])
        #expect(full["1"] == "live•mbid:m1")
        #expect(full["3"] == "live•mbid:m2")
        // One untagged sibling keeps the merged album.
        let partial = keys([
            T(id: "1", album: "Live", artist: "X", musicBrainzReleaseID: "m1"),
            T(id: "2", album: "Live", artist: "X", musicBrainzReleaseID: "m1"),
            T(id: "3", album: "Live", artist: "X"),
        ])
        #expect(Set(partial.values) == ["live"])
    }

    @Test func twoTrackArtistsSplitOnlyWithEnoughTracks() {
        let four = keys([
            T(id: "1", album: "Untitled Session", artist: "P"), T(id: "2", album: "Untitled Session", artist: "P"),
            T(id: "3", album: "Untitled Session", artist: "Q"), T(id: "4", album: "Untitled Session", artist: "Q"),
        ])
        #expect(four["1"] == "untitled session•artistcluster:p")
        #expect(four["3"] == "untitled session•artistcluster:q")
        let three = keys([
            T(id: "1", album: "Untitled Session", artist: "P"), T(id: "2", album: "Untitled Session", artist: "P"),
            T(id: "3", album: "Untitled Session", artist: "Q"),
        ])
        #expect(Set(three.values) == ["untitled session"])
    }

    @Test func releaseYearsSplitFullyTaggedTracks() {
        let result = keys([
            T(id: "1", album: "Self Titled", artist: "R", embeddedReleaseYear: 1999),
            T(id: "2", album: "Self Titled", artist: "R", embeddedReleaseYear: 2009),
        ])
        #expect(result["1"] == "self titled•year:1999")
        #expect(result["2"] == "self titled•year:2009")
        let untagged = keys([
            T(id: "1", album: "Self Titled", artist: "R", embeddedReleaseYear: 1999),
            T(id: "2", album: "Self Titled", artist: "R"),
        ])
        #expect(Set(untagged.values) == ["self titled"])
    }

    @Test func dragAssignmentAndProgramsAreExplicit() {
        let program = T.Program(key: "album•folder:program-G", artist: "Disc Artist")
        let result = keys([
            T(id: "1", album: "Album", albumArtist: "A", artist: "A"),
            T(id: "2", album: "Album", albumArtist: "B", artist: "B"),
            // Dragged into A's album.
            T(id: "3", album: "Album", artist: "C", assignedGroupKey: "album•albumartist:a"),
            // A stale drag key for another title is ignored.
            T(id: "4", album: "Album", albumArtist: "B", artist: "B", assignedGroupKey: "other•albumartist:a"),
            T(id: "5", album: "Album", artist: "Disc Artist", program: program),
        ])
        #expect(result["1"] == "album•albumartist:a")
        #expect(result["3"] == "album•albumartist:a")
        #expect(result["4"] == "album•albumartist:b")
        #expect(result["5"] == "album•folder:program-G")
        let disc = LegacyGrouping.build([T(id: "5", album: "Album", artist: "x", program: program)])[0]
        #expect(disc.artistDisplayName == "Disc Artist")
    }

    @Test func unknownAlbumAliasesShareOneAlbum() {
        let result = keys([
            T(id: "1", album: "", artist: "A"), T(id: "2", album: "Unknown Album", artist: "B"),
            T(id: "3", album: " 未知专辑 ", artist: "C"),
        ])
        #expect(Set(result.values) == ["未知专辑"])
    }

    @Test func programKeyFromSidecar() throws {
        let group = "5A0F3C2E-1111-4222-8333-944455556666"
        let meta = LJ([
            "album": "Disc", "artist": "Artist",
            "mediaLocator": ["kind": "managed"],
            "audioProperties": ["mediaSelection": ["groupID": group.lowercased(), "albumArtist": "Disc Artist"]],
        ] as [String: Any])
        let track = T(id: "S1", meta: meta)
        #expect(track.program?.key == "disc•folder:program-\(group)")
        #expect(track.program?.artist == "Disc Artist")
        // A drag assignment turns the program grouping off.
        var dragged = meta.value as! [String: Any]
        dragged["userMetadataOverride"] = ["albumGroupKey": "disc", "editedAt": "2026-01-01T00:00:00Z"]
        #expect(T(id: "S1", meta: LJ(dragged)).program == nil)
    }

    func groupedLibrary() throws -> (URL, MigrationMediaTests) {
        let fixture = MigrationMediaTests()
        let root = fixture.temp("group-old")
        try fixture.write(root, "library.json", ["schemaVersion": 1, "libraryID": "LIB-G", "mode": "managed", "displayName": "Grouped"])
        for (id, albumArtist) in [("A1", "Queen"), ("A2", "Queen"), ("B1", "ABBA")] {
            try writeTrack(fixture, root, id, albumArtist: albumArtist)
            try fixture.bytes(root, "Tracks/\(id)/audio.mp3", id)
        }
        try fixture.write(root, "Albums/\(sidecarID)/meta.json", [
            "id": sidecarID, "canonicalKey": "greatest hits•albumartist:queen", "displayTitle": "Greatest Hits",
            "primaryArtistCanonicalName": "queen",
        ])
        return (root, fixture)
    }

    let sidecarID = "11111111-2222-4333-8444-555555555555"

    func writeTrack(_ fixture: MigrationMediaTests, _ root: URL, _ id: String, albumArtist: String) throws {
        var meta = fixture.meta(id, title: id, locator: fixture.managed("Tracks/\(id)/audio.mp3"))
        meta["album"] = "Greatest Hits"
        meta["albumArtist"] = albumArtist
        try fixture.write(root, "Tracks/\(id)/meta.json", meta)
    }

    /// Paused, then one track's album artist changes: its untouched
    /// siblings move with the regrouped album (§14.4 resume, D9).
    @Test func resumeRegroupsUnchangedSiblings() throws {
        let (root, fixture) = try groupedLibrary()
        let target = fixture.temp("group-new").appendingPathComponent("Grouped.muci-migrating")
        let control = MigrationControl()
        #expect(throws: MigrationError.cancelled) {
            _ = try LegacyMigrator(legacyRoot: root, targetRoot: target, control: control) { progress in
                if progress.stage == "segments" { control.cancel() }
            }.run()
        }
        // The whole bucket now has one album artist: v1 no longer splits it.
        try writeTrack(fixture, root, "B1", albumArtist: "Queen ")
        let report = try LegacyMigrator(legacyRoot: root, targetRoot: target).run()
        #expect(report.failures.isEmpty, "\(report.checks.filter { $0.value != "ok" })")
        #expect(report.restartedBecause == nil)
        #expect(report.reprocessedTracks == 1)
        #expect(report.regroupedTracks == 2)

        let store = try LibraryStore(rootURL: target)
        defer { try? store.pool.close() }
        try store.pool.read { db in
            let keys = try String.fetchAll(db, sql: "SELECT DISTINCT a.canonical_key FROM track t JOIN album a ON a.id = t.album_id")
            // One album artist left: v1 no longer disambiguates the title.
            #expect(keys == ["greatest hits"])
            // The runtime-only ABBA album is gone with its group; the v1
            // sidecar album stays (empty, as v1 kept it).
            let albums = try String.fetchAll(db, sql: "SELECT canonical_key FROM album ORDER BY 1")
            #expect(albums == ["greatest hits", "greatest hits•albumartist:queen"])
        }
    }

    /// A sidecar album keeps its UUID; a group v1 only showed at runtime
    /// gets an album with a derived ID; verification checks every track.
    @Test func migrationKeepsSidecarAlbumsAndCreatesRuntimeOnes() throws {
        let (root, fixture) = try groupedLibrary()
        let target = fixture.temp("group-new").appendingPathComponent("Grouped.muci-migrating")
        let report = try LegacyMigrator(legacyRoot: root, targetRoot: target).run()
        #expect(report.failures.isEmpty, "\(report.checks.filter { $0.value != "ok" })")
        #expect(report.checks["albums.grouping"] == "ok")
        #expect(report.counts["albums.runtimeOnly"] == 1)
        #expect(report.anomalies["track.albumNotMatched"] == nil)

        let store = try LibraryStore(rootURL: target)
        defer { try? store.pool.close() }
        try store.pool.read { db in
            let albums = try Row.fetchAll(db, sql: "SELECT t.id, t.album_id, a.canonical_key, a.artist_display FROM track t JOIN album a ON a.id = t.album_id ORDER BY t.id")
            #expect(albums.map { $0["album_id"] as String }[0...1] == [sidecarID, sidecarID])
            #expect(albums[2]["canonical_key"] as String == "greatest hits•albumartist:abba")
            #expect(albums[2]["album_id"] as String == derivedID("v1-album:greatest hits•albumartist:abba"))
            #expect(albums[2]["artist_display"] as String == "ABBA")
        }
    }
}
