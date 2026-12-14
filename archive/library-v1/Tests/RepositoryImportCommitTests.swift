import Foundation
@testable import kmgccc_player
import XCTest

private final class SidecarWriteSpy: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [UUID: Int] = [:]
    var failingIDs: Set<UUID> = []

    func write(_ track: Track) -> Bool {
        lock.withLock { counts[track.id, default: 0] += 1 }
        return !failingIDs.contains(track.id)
    }

    func count(for id: UUID) -> Int { lock.withLock { counts[id, default: 0] } }
}

@MainActor
final class RepositoryImportCommitTests: XCTestCase {
    func testReloadRescansWhenImportCommitsAfterItsDiskSnapshot() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.cleanup() }
        let gate = SuspendedLibraryScan()
        let repository = SwiftDataLibraryRepository(
            libraryService: fixture.libraryService,
            scanLibrary: { await gate.scan(paths: $0) }
        )
        let reload = Task { await repository.reloadFromLibrary() }
        await gate.waitForFirstScan()
        let imported = makeTrack(title: "New song", root: fixture.paths.rootURL)
        let committed = await repository.commitImportedTracks([imported])
        XCTAssertEqual(committed.persistedTrackIDs, [imported.id])
        await gate.resume()
        await reload.value

        let tracks = await repository.fetchTracks(in: nil)
        XCTAssertEqual(tracks.map(\.id), [imported.id])
    }

    func testReloadRescansWhenTrackIsDeletedAfterItsDiskSnapshot() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.cleanup() }
        let gate = SuspendedLibraryScan()
        let repository = SwiftDataLibraryRepository(
            libraryService: fixture.libraryService,
            scanLibrary: { await gate.scan(paths: $0) }
        )
        let track = makeTrack(title: "Removed song", root: fixture.paths.rootURL)
        _ = await repository.commitImportedTracks([track])
        let reload = Task { await repository.reloadFromLibrary() }
        await gate.waitForFirstScan()
        try await repository.deleteTrack(track)
        await gate.resume()
        await reload.value

        let tracks = await repository.fetchTracks(in: nil)
        XCTAssertTrue(tracks.isEmpty)
    }

    func testRepeatedCommitKeepsOneRuntimeInstancePerTrackID() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.cleanup() }
        let repository = fixture.makeRepository(importWriter: { _, _ in true })
        let original = makeTrack(title: "Song", root: fixture.paths.rootURL)
        _ = await repository.commitImportedTracks([original])
        let copy = makeTrack(title: "Song", root: fixture.paths.rootURL, id: original.id)

        let result = await repository.commitImportedTracks([copy])

        XCTAssertEqual(result.persistedTrackIDs, [original.id])
        let tracks = await repository.fetchTracks(ids: [original.id])
        XCTAssertEqual(tracks.count, 1)
        XCTAssertTrue(tracks.first === original)
    }

    func testSingleTrackEditReprojectsOldAndNewCollections() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.cleanup() }
        let repository = SwiftDataLibraryRepository(libraryService: fixture.libraryService)
        let moved = makeTrack(title: "Moved", root: fixture.paths.rootURL)
        moved.artist = "Previous Artist"
        moved.album = "Previous Album"
        let untouched = makeTrack(title: "Untouched", root: fixture.paths.rootURL)
        untouched.artist = "Other Artist"
        untouched.album = "Other Album"
        let imported = await repository.commitImportedTracks([moved, untouched])
        XCTAssertEqual(imported.persistedTrackIDs.count, 2)
        let oldEntries = await repository.fetchAlbumEntries()
        let untouchedID = try XCTUnwrap(oldEntries.first { $0.displayTitle == "Other Album" }).id

        moved.artist = "New Artist"
        moved.album = "New Album"
        let saved = await repository.persistTrackMetaOnly([moved], reason: "testCollectionMove")
        XCTAssertEqual(saved.persistedTrackIDs, [moved.id])

        let albums = await repository.fetchAlbumEntries()
        let artists = await repository.fetchArtistEntries()
        XCTAssertEqual(albums.first { $0.displayTitle == "New Album" }?.trackCount, 1)
        XCTAssertEqual(albums.first { $0.displayTitle == "Other Album" }?.id, untouchedID)
        XCTAssertFalse(albums.contains { $0.displayTitle == "Previous Album" && $0.trackCount != 0 })
        XCTAssertEqual(artists.first { $0.displayName == "New Artist" }?.trackCount, 1)
        XCTAssertFalse(artists.contains { $0.displayName == "Previous Artist" && $0.trackCount != 0 })
    }

    func testIncompleteReloadRetainsTracksPlaylistManifestAndSearch() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.cleanup() }
        let index = LibrarySearchIndex(paths: fixture.paths)
        let repository = SwiftDataLibraryRepository(libraryService: fixture.libraryService, searchIndex: index)
        let damaged = makeTrack(title: "Quartz", root: fixture.paths.rootURL)
        let healthy = makeTrack(title: "Granite", root: fixture.paths.rootURL)
        let committed = await repository.commitImportedTracks([damaged, healthy])
        XCTAssertEqual(Set(committed.persistedTrackIDs), Set([damaged.id, healthy.id]))
        let playlist = try await repository.createPlaylist(name: "Minerals")
        try await repository.replacePlaylistTracks([damaged], in: playlist, itemAddedAt: [:])
        let successfulLoad = await repository.reloadFromLibrary()
        XCTAssertEqual(successfulLoad, .loaded)
        let initialHits = await index.search(query: "Quartz")
        XCTAssertEqual(initialHits.map(\.trackID), [damaged.id])

        let manifestURL = fixture.paths.libraryScanManifestURL
        let acceptedManifest = try Data(contentsOf: manifestURL)
        let metaURL = fixture.paths.trackMetaURL(for: damaged.id)
        let originalMeta = try Data(contentsOf: metaURL)
        try Data("{broken".utf8).write(to: metaURL, options: .atomic)

        let reload = await repository.reloadFromLibrary()
        XCTAssertEqual(reload, .incomplete(.unreadableRecords(1)))
        let rebuild = await repository.clearIndexCacheAndRebuild()
        XCTAssertEqual(rebuild, reload)
        let coldRepository = SwiftDataLibraryRepository(libraryService: fixture.libraryService)
        let coldLoad = await coldRepository.reloadFromLibrary()
        XCTAssertEqual(coldLoad, reload)
        let coldTracks = await coldRepository.fetchTracks(in: nil)
        XCTAssertTrue(coldTracks.isEmpty)

        let tracks = await repository.fetchTracks(in: nil)
        let playlists = await repository.fetchPlaylists()
        let hits = await index.search(query: "Quartz")
        XCTAssertEqual(Set(tracks.map(\.id)), Set([damaged.id, healthy.id]))
        XCTAssertEqual(playlists.first?.tracks.map(\.id), [damaged.id])
        XCTAssertEqual(hits.map(\.trackID), [damaged.id])
        XCTAssertEqual(try Data(contentsOf: manifestURL), acceptedManifest)

        try originalMeta.write(to: metaURL, options: .atomic)
        let playlistURL = fixture.paths.playlistURL(for: playlist.id)
        let originalPlaylist = try Data(contentsOf: playlistURL)
        try Data("{broken".utf8).write(to: playlistURL, options: .atomic)
        let playlistFailure = await repository.reloadFromLibrary()
        XCTAssertEqual(playlistFailure, .incomplete(.unreadableRecords(1)))
        XCTAssertEqual(try Data(contentsOf: manifestURL), acceptedManifest)
        try originalPlaylist.write(to: playlistURL, options: .atomic)
        let recovered = await repository.reloadFromLibrary()
        XCTAssertEqual(recovered, .loaded)
        XCTAssertNil(repository.lastScanFailure)
        await index.close()
    }

    func testUnavailableTracksDirectoryDiffersFromConfirmedEmptyLibrary() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.cleanup() }
        let index = LibrarySearchIndex(paths: fixture.paths)
        let repository = SwiftDataLibraryRepository(libraryService: fixture.libraryService, searchIndex: index)
        let track = makeTrack(title: "Quartz", root: fixture.paths.rootURL)
        _ = await repository.commitImportedTracks([track])
        let successfulLoad = await repository.reloadFromLibrary()
        XCTAssertEqual(successfulLoad, .loaded)
        _ = await index.search(query: "Quartz")

        let tracksRoot = fixture.paths.tracksRootURL
        let offlineDirectory = fixture.root.appendingPathComponent("offline-tracks", isDirectory: true)
        try FileManager.default.moveItem(at: tracksRoot, to: offlineDirectory)
        let failedLoad = await repository.reloadFromLibrary()
        let retained = await repository.fetchTracks(in: nil)
        XCTAssertEqual(failedLoad, .incomplete(.unavailable))
        XCTAssertEqual(retained.map(\.id), [track.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: tracksRoot.path))

        try FileManager.default.moveItem(at: offlineDirectory, to: tracksRoot)
        try FileManager.default.removeItem(at: fixture.paths.trackFolderURL(for: track.id))
        let emptyLoad = await repository.reloadFromLibrary()
        let remaining = await repository.fetchTracks(in: nil)
        let emptyHits = await index.search(query: "Quartz")
        XCTAssertEqual(emptyLoad, .loaded)
        XCTAssertTrue(remaining.isEmpty)
        XCTAssertTrue(emptyHits.isEmpty)
        await index.close()
    }

    func testDuplicateCommitInputWritesAndAttachesOnce() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.cleanup() }
        let spy = SidecarWriteSpy()
        let repository = fixture.makeRepository(importWriter: { track, _ in spy.write(track) })
        let track = makeTrack(title: "Song", root: fixture.paths.rootURL)

        let result = await repository.commitImportedTracks([track, track])

        XCTAssertEqual(result.persistedTrackIDs, [track.id])
        XCTAssertEqual(spy.count(for: track.id), 1)
        let tracks = await repository.fetchTracks(in: nil)
        XCTAssertEqual(tracks.map(\.id), [track.id])
    }

    func testTrackPublishedDuringVisibilityGateIsNotAttachedAgain() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.cleanup() }
        let repository = fixture.makeRepository(importWriter: { _, _ in true })
        let imported = makeTrack(title: "Song", root: fixture.paths.rootURL)
        let published = makeTrack(title: "Song", root: fixture.paths.rootURL, id: imported.id)

        let result = await repository.commitImportedTracks([imported]) { ids in
            await repository.addTrack(published)
            return Set(ids)
        }

        XCTAssertEqual(result.persistedTrackIDs, [imported.id])
        let tracks = await repository.fetchTracks(in: nil)
        XCTAssertEqual(tracks.count, 1)
        XCTAssertTrue(tracks.first === published)
    }

    func testCommitWritesEachSidecarOnceAndAttachesOnlySuccessfulTracks() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.cleanup() }
        let spy = SidecarWriteSpy()
        let success = makeTrack(title: "Success", root: fixture.paths.rootURL)
        let failure = makeTrack(title: "Failure", root: fixture.paths.rootURL)
        spy.failingIDs = [failure.id]
        let repository = fixture.makeRepository(importWriter: { track, _ in spy.write(track) })

        let result = await repository.commitImportedTracks([success, failure])

        XCTAssertEqual(result.persistedTrackIDs, [success.id])
        XCTAssertEqual(result.failedTrackIDs, [failure.id])
        XCTAssertEqual(spy.count(for: success.id), 1)
        XCTAssertEqual(spy.count(for: failure.id), 1)
        let tracks = await repository.fetchTracks(in: nil)
        XCTAssertEqual(tracks.map(\.id), [success.id])
    }

    func testFailedMembershipMergeLeavesRuntimeLocatorAndPlaylistUntouched() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.cleanup() }
        let sourceID = UUID()
        let original = kmgccc_player.ReferencedFileLocator(
            fileBookmarkData: Data("old".utf8),
            sourceMemberships: [],
            lastKnownPath: "/old",
            fingerprint: .init(fileSize: 1, modifiedAt: 1)
        )
        let track = makeTrack(title: "Existing", root: fixture.paths.rootURL, locator: original)
        let repository = fixture.makeRepository(
            importWriter: { _, _ in true },
            locatorWriter: { _, _, _, _ in false }
        )
        _ = await repository.commitImportedTracks([track])
        let playlist = try await repository.createPlaylist(name: "Playlist")
        let incoming = kmgccc_player.ReferencedFileLocator(
            fileBookmarkData: Data("new".utf8),
            sourceMemberships: [.init(sourceID: sourceID, relativePath: "song.mp3")],
            primarySourceID: sourceID,
            lastKnownPath: "/new",
            fingerprint: .init(fileSize: 1, modifiedAt: 1)
        )

        do {
            try await repository.mergeReferencedLocator(incoming, into: track)
            XCTFail("Expected sidecar failure")
        } catch {}

        XCTAssertEqual(track.mediaLocator, .referenced(original))
        XCTAssertTrue(playlist.tracks.isEmpty)
    }

    func testSuccessfulMembershipMergeClearsStaleMissingAvailability() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.cleanup() }
        let sourceID = UUID()
        let original = kmgccc_player.ReferencedFileLocator(
            fileBookmarkData: Data("old".utf8),
            sourceMemberships: [],
            lastKnownPath: "/old",
            fingerprint: .init(fileSize: 1, modifiedAt: 1)
        )
        let track = Track(
            title: "Existing",
            fileBookmarkData: original.fileBookmarkData,
            mediaLocator: .referenced(original),
            availability: .missing,
            libraryRootSnapshot: fixture.paths.rootURL.path
        )
        let repository = fixture.makeRepository(importWriter: { _, _ in true })
        _ = await repository.commitImportedTracks([track])

        let incoming = kmgccc_player.ReferencedFileLocator(
            fileBookmarkData: Data("new".utf8),
            sourceMemberships: [.init(sourceID: sourceID, relativePath: "song.mp3")],
            primarySourceID: sourceID,
            lastKnownPath: "/new",
            fingerprint: .init(fileSize: 1, modifiedAt: 2)
        )

        try await repository.mergeReferencedLocator(incoming, into: track)

        XCTAssertEqual(track.availability, .available)
        XCTAssertTrue(track.isPlayable)
        XCTAssertEqual(track.mediaLocator.referencedFile?.lastKnownPath, "/new")
    }

    func testPlaylistCreationFailureDoesNotPublishRuntimePlaylist() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.cleanup() }
        try FileManager.default.removeItem(at: fixture.paths.playlistsRootURL)
        try Data("not-a-directory".utf8).write(to: fixture.paths.playlistsRootURL)
        let repository = fixture.makeRepository(importWriter: { _, _ in true })

        do {
            _ = try await repository.createPlaylist(name: "Must Fail")
            XCTFail("expected typed playlist persistence failure")
        } catch let error as LibraryPlaylistPersistenceError {
            guard case .writeFailed = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }

        let playlists = await repository.fetchPlaylists()
        XCTAssertTrue(playlists.isEmpty)
    }

    func testPlaylistUpdateFailureKeepsRuntimeAndDiskSnapshotUnchanged() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.cleanup() }
        let repository = fixture.makeRepository(importWriter: { _, _ in true })
        let playlist = try await repository.createPlaylist(name: "Original")
        let originalSidecar = try XCTUnwrap(
            fixture.libraryService.loadPlaylistSidecar(playlistID: playlist.id)
        )

        try FileManager.default.setAttributes(
            [.posixPermissions: 0o500],
            ofItemAtPath: fixture.paths.playlistsRootURL.path
        )
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: fixture.paths.playlistsRootURL.path
            )
        }

        do {
            try await repository.renamePlaylist(playlist, name: "Lost Rename")
            XCTFail("expected typed playlist persistence failure")
        } catch let error as LibraryPlaylistPersistenceError {
            guard case .writeFailed = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }

        XCTAssertEqual(playlist.name, "Original")
        let persisted = try XCTUnwrap(
            fixture.libraryService.loadPlaylistSidecar(playlistID: playlist.id)
        )
        XCTAssertEqual(persisted.name, originalSidecar.name)
    }

    func testPlaylistMembershipWriteFailureKeepsRuntimeAndDiskSnapshotUnchanged() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.cleanup() }
        let repository = fixture.makeRepository(importWriter: { _, _ in true })
        let playlist = try await repository.createPlaylist(name: "Membership")
        let track = makeTrack(title: "Must Not Appear", root: fixture.paths.rootURL)

        try FileManager.default.setAttributes(
            [.posixPermissions: 0o500],
            ofItemAtPath: fixture.paths.playlistsRootURL.path
        )
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: fixture.paths.playlistsRootURL.path
            )
        }

        do {
            try await repository.addTracks([track], to: playlist)
            XCTFail("expected typed playlist persistence failure")
        } catch let error as LibraryPlaylistPersistenceError {
            guard case .writeFailed = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }

        XCTAssertTrue(playlist.tracks.isEmpty)
        let persisted = try XCTUnwrap(
            fixture.libraryService.loadPlaylistSidecar(playlistID: playlist.id)
        )
        XCTAssertTrue(persisted.items.isEmpty)
    }

    func testPlaylistSnapshotReplacementRestoresOrderAndOriginalDates() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.cleanup() }
        let repository = fixture.makeRepository(importWriter: { _, _ in true })
        let playlist = try await repository.createPlaylist(name: "Rollback")
        let first = makeTrack(title: "First", root: fixture.paths.rootURL)
        let second = makeTrack(title: "Second", root: fixture.paths.rootURL)
        try await repository.addTracks([first, second], to: playlist)
        let originalDateMap = await repository.fetchPlaylistItemAddedAtMap()
        let originalDates = try XCTUnwrap(originalDateMap[playlist.id])

        try await repository.removeTracks([first], from: playlist)
        try await repository.replacePlaylistTracks(
            [first, second],
            in: playlist,
            itemAddedAt: originalDates
        )

        XCTAssertEqual(playlist.tracks.map(\.id), [first.id, second.id])
        let restoredDateMap = await repository.fetchPlaylistItemAddedAtMap()
        XCTAssertEqual(restoredDateMap[playlist.id], originalDates)
        let persisted = try XCTUnwrap(
            fixture.libraryService.loadPlaylistSidecar(playlistID: playlist.id)
        )
        XCTAssertEqual(persisted.items.map(\.trackID), [first.id, second.id])
        for item in persisted.items {
            XCTAssertEqual(
                item.addedAt.timeIntervalSince1970,
                try XCTUnwrap(originalDates[item.trackID]).timeIntervalSince1970,
                accuracy: 1
            )
        }
    }

    func testPlaylistDeleteFailureKeepsRuntimeAndDiskSnapshotUnchanged() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.cleanup() }
        let repository = fixture.makeRepository(importWriter: { _, _ in true })
        let playlist = try await repository.createPlaylist(name: "Keep Me")

        try FileManager.default.setAttributes(
            [.posixPermissions: 0o500],
            ofItemAtPath: fixture.paths.playlistsRootURL.path
        )
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: fixture.paths.playlistsRootURL.path
            )
        }

        do {
            try await repository.deletePlaylist(playlist)
            XCTFail("expected typed playlist persistence failure")
        } catch let error as LibraryPlaylistPersistenceError {
            guard case .deleteFailed = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }

        let playlists = await repository.fetchPlaylists()
        XCTAssertEqual(playlists.map(\.id), [playlist.id])
        XCTAssertNotNil(fixture.libraryService.loadPlaylistSidecar(playlistID: playlist.id))
    }

    func testMembershipPersistenceFailureRestoresActorState() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.cleanup() }
        let store = ReferencedPlaylistMembershipStore(paths: fixture.paths)
        let playlistID = UUID()
        let existingTrackID = UUID()
        let rejectedTrackID = UUID()
        try await store.recordSourceContribution(
            playlistID: playlistID,
            trackID: existingTrackID,
            bindingIDs: [UUID()]
        )

        try FileManager.default.setAttributes(
            [.posixPermissions: 0o500],
            ofItemAtPath: fixture.paths.sourcesRootURL.path
        )
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: fixture.paths.sourcesRootURL.path
            )
        }

        do {
            try await store.recordManualAddition(
                playlistID: playlistID,
                trackIDs: [rejectedTrackID]
            )
            XCTFail("expected membership persistence failure")
        } catch {}

        let inMemoryTrackIDs = Set(try await store.loadAll().map(\.trackID))
        XCTAssertEqual(inMemoryTrackIDs, [existingTrackID])
    }

    func testNewerSchemaTrackIsReportedAsNewerAndNeverTreatedAsDamaged() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.cleanup() }

        let trackID = UUID()
        try FileManager.default.createDirectory(
            at: fixture.paths.trackFolderURL(for: trackID),
            withIntermediateDirectories: true
        )
        let sidecar = kmgccc_player.TrackSidecar(
            id: trackID,
            title: "Future",
            artist: "Artist",
            album: "Album",
            duration: 1,
            addedAt: Date(timeIntervalSince1970: 1_760_000_000),
            importedAt: nil,
            lyricsTimeOffsetMs: nil,
            originalFilePath: nil,
            audioFileName: "audio.flac",
            artworkFileName: nil,
            lyricsFileName: nil,
            lyricsType: nil,
            ttmlLyricsFileName: nil,
            ncmSourcePath: nil,
            mediaLocator: .managed(libraryRelativePath: "Tracks/\(trackID.uuidString)/audio.flac")
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try encoder.encode(sidecar)) as? [String: Any]
        )
        object["schemaVersion"] = kmgccc_player.TrackSidecar.currentSchemaVersion + 1
        try JSONSerialization.data(withJSONObject: object).write(
            to: fixture.paths.trackMetaURL(for: trackID)
        )

        let snapshot = await Task.detached {
            LibraryDiskScanner(paths: fixture.paths).scanAll()
        }.value
        XCTAssertEqual(snapshot.newerSchemaTrackCount, 1)
        XCTAssertNil(snapshot.failure)
        XCTAssertTrue(snapshot.trackMetas.isEmpty)

        let repository = SwiftDataLibraryRepository(libraryService: fixture.libraryService)
        await repository.reloadFromLibrary()
        XCTAssertEqual(repository.newerSchemaTrackCount, 1)
        let tracks = await repository.fetchTracks(in: nil)
        XCTAssertTrue(tracks.isEmpty)
    }

    func testUnchangedMetadataSyncDoesNotOpenMaintenanceTransaction() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.cleanup() }

        let trackID = UUID()
        let folder = fixture.paths.trackFolderURL(for: trackID)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data().write(to: folder.appendingPathComponent("audio.flac"))
        let sidecar = kmgccc_player.TrackSidecar(
            id: trackID,
            title: "Song",
            artist: "Artist",
            album: "Album",
            duration: 1,
            addedAt: Date(timeIntervalSince1970: 1_760_000_000),
            importedAt: nil,
            lyricsTimeOffsetMs: nil,
            originalFilePath: nil,
            audioFileName: "audio.flac",
            artworkFileName: nil,
            lyricsFileName: nil,
            lyricsType: nil,
            ttmlLyricsFileName: nil,
            ncmSourcePath: nil,
            mediaLocator: .managed(libraryRelativePath: "Tracks/\(trackID.uuidString)/audio.flac")
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(sidecar).write(to: fixture.paths.trackMetaURL(for: trackID))

        let libraryID = UUID()
        let journal = LibraryMutationJournal(paths: fixture.paths, libraryID: libraryID)
        let coordinator = LibraryMutationCoordinator(
            libraryID: libraryID,
            sessionGeneration: 1,
            journal: journal
        )
        let repository = SwiftDataLibraryRepository(
            libraryService: fixture.libraryService,
            mutationCoordinator: coordinator
        )

        await repository.reloadFromLibrary()
        let tracks = await repository.fetchTracks(in: nil)
        XCTAssertEqual(tracks.map(\.id), [trackID])
        let completedAfterFirstReload = try await journal.completedIntents()
        XCTAssertFalse(
            completedAfterFirstReload.isEmpty,
            "the first reload writes the artist and album sidecars"
        )

        await repository.reloadFromLibrary()
        let completedAfterSecondReload = try await journal.completedIntents()
        XCTAssertEqual(
            completedAfterSecondReload.count,
            completedAfterFirstReload.count,
            "an unchanged metadata projection must not open a maintenance transaction"
        )
    }

    private func makeTrack(
        title: String,
        root: URL,
        locator: kmgccc_player.ReferencedFileLocator? = nil,
        id: UUID = UUID()
    ) -> Track {
        let referenced = locator ?? kmgccc_player.ReferencedFileLocator(
            fileBookmarkData: Data("bookmark".utf8),
            lastKnownPath: "/file",
            fingerprint: .init(fileSize: 1, modifiedAt: 1)
        )
        return Track(
            id: id,
            title: title,
            fileBookmarkData: referenced.fileBookmarkData,
            mediaLocator: .referenced(referenced),
            libraryRootSnapshot: root.path
        )
    }
}

/// Holds `reloadFromLibrary()` after its first disk snapshot so the test can
/// commit or delete a song before the reload publishes. Continuations keep the
/// hand-off inside an actor; `XCTestExpectation` is not Sendable and cannot be
/// stored here under Swift 6 strict concurrency.
private actor SuspendedLibraryScan {
    private var isFirstScan = true
    private var firstScanWaiters: [CheckedContinuation<Void, Never>] = []
    private var resumeContinuation: CheckedContinuation<Void, Never>?

    func scan(paths: kmgccc_player.LibraryPaths) async -> kmgccc_player.LibraryDiskSnapshot {
        let snapshot = await Task.detached { LibraryDiskScanner(paths: paths).scanAll() }.value
        if isFirstScan {
            isFirstScan = false
            let waiters = firstScanWaiters
            firstScanWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
            await withCheckedContinuation { resumeContinuation = $0 }
        }
        return snapshot
    }

    /// Returns once the first disk snapshot has been taken and the reload is
    /// suspended on `resume()`.
    func waitForFirstScan() async {
        guard isFirstScan else { return }
        await withCheckedContinuation { firstScanWaiters.append($0) }
    }

    func resume() {
        resumeContinuation?.resume()
        resumeContinuation = nil
    }
}

@MainActor
private struct RepositoryFixture {
    let root: URL
    let paths: kmgccc_player.LibraryPaths
    let libraryService: LocalLibraryService

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        paths = kmgccc_player.LibraryPaths(rootURL: root)
        try paths.createRequiredDirectories()
        libraryService = LocalLibraryService(paths: paths, preferenceStatsService: PreferenceStatsService())
    }

    func makeRepository(
        importWriter: @escaping (Track, String) -> Bool,
        locatorWriter: @escaping (
            Track,
            kmgccc_player.TrackMediaLocator,
            kmgccc_player.TrackAvailability,
            String
        ) -> Bool = { _, _, _, _ in true }
    ) -> SwiftDataLibraryRepository {
        SwiftDataLibraryRepository(
            libraryService: libraryService,
            importSidecarWriter: importWriter,
            locatorSidecarWriter: locatorWriter
        )
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }
}
