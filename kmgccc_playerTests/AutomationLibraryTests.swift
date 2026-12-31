import AppKit
import AVFoundation
@testable import MuciLibraryStore
import PlayerAutomationIPC
import PlayerAutomationProtocol
import XCTest
@testable import kmgccc_player
@testable import MuciBackgroundWork
@testable import MuciModels
@testable import MuciPlayer

/// design §19: the control interface on a library, asked over its real
/// socket.
@MainActor
final class AutomationLibraryTests: XCTestCase {
    private var root: URL!
    private var music: URL!
    private var host: AppSessionHost!
    private var server: AutomationIPCServer!
    private var client: AutomationIPCClient!
    private var libraryIDs: Set<String> = []

    /// Confirmations are answered yes for the development identity only.
    override class func setUp() {
        setenv("KMGCCC_AUTOMATION_UNATTENDED", "1", 1)
        _ = AutomationUnattended.isActive
    }

    /// The test host is the regular App binary; it opts into unattended
    /// confirmations in `setUp` above so the scope prompts never block a run.
    func testUnattendedConfirmationsAreOnInTheTestHost() {
        XCTAssertTrue(AutomationUnattended.isActive)
    }

    override func setUp() async throws {
        // Socket paths are short.
        root = URL(fileURLWithPath: "/private/tmp/muci-\(UUID().uuidString.prefix(8))", isDirectory: true)
        music = root.appendingPathComponent("Music", isDirectory: true)
        let files = FileManager.default
        try files.createDirectory(at: music, withIntermediateDirectories: true)
        try files.createDirectory(at: root.appendingPathComponent("IPC"), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        let libraries = LibraryManager(registryURL: root.appendingPathComponent("Registry.json"), legacyRegistryURL: root.appendingPathComponent("Old.json"),
                                       defaultRoots: [root.appendingPathComponent("Standard")]) { [root] in
            try FileManager.default.moveItem(at: $0, to: root!.appendingPathComponent("Recycled-\(UUID().uuidString)"))
        }
        host = AppSessionHost(libraries: libraries, looksUpOnline: false)
        host.backgroundWorkScheduler.start()
        let socket = root.appendingPathComponent("IPC/a.sock")
        server = try AutomationIPCServer(appSession: host, bundleIdentifier: "kmgccc.player.tests.\(UUID().uuidString)", socketURL: socket,
                                         appSupportDirectoryURL: root.appendingPathComponent("Support"), ioTimeout: 30)
        try await server.start()
        client = try AutomationIPCClient(socketPath: socket.path, configuration: try AutomationIPCConfiguration(
            ioTimeout: 30, sharedSecret: try AutomationIPCSecretStore.load(forSocketPath: socket.path)), clientIDHint: "tests", displayName: "Tests")
    }

    override func tearDown() async throws {
        await server?.stop()
        for entry in host?.libraries.libraries ?? [] { libraryIDs.insert(entry.id) }
        if let session = host?.storeSession {
            await session.quiesce()
            await session.close()
        }
        host = nil
        for id in libraryIDs { try? FileManager.default.removeItem(at: LibraryDerivedData.root(libraryID: id)) }
        libraryIDs = []
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: Asking

    private func send(_ method: String, _ params: [String: Any] = [:]) async throws -> AutomationResponse {
        let object = try JSONDecoder().decode(AutomationJSONValue.self, from: JSONSerialization.data(withJSONObject: params))
        let request = AutomationRequest(method: method, params: params.isEmpty ? nil : object, context: AutomationRequestContext(caller: "test"))
        let client = client!
        return try await Task.detached { try client.send(request, timeout: 30) }.value
    }

    /// The answer as plain JSON.
    @discardableResult
    private func ask(_ method: String, _ params: [String: Any] = [:], line: UInt = #line) async throws -> [String: Any] {
        let response = try await send(method, params)
        if let error = response.error { XCTFail("\(method): \(error.code) \(error.message) \(String(describing: error.details))", line: line) }
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: AutomationWireCoding.encoder().encode(try XCTUnwrap(response.result, line: line))) as? [String: Any], line: line)
    }

    private func refused(_ code: AutomationErrorCode, _ method: String, _ params: [String: Any] = [:], line: UInt = #line) async throws {
        let response = try await send(method, params)
        XCTAssertEqual(response.error?.code, code, "\(method): \(response.error?.message ?? "answered")", line: line)
    }

    private func grant(_ scopes: AutomationScope...) async throws {
        for scope in scopes { try await ask(AutomationMethod.automationGrantScope, ["scope": scope.rawValue, "confirm": true]) }
    }

    private func requireConfirmations() throws {
        try XCTSkipUnless(AutomationUnattended.isActive, "Needs the development identity")
    }

    /// Waits for the job an answer holds.
    @discardableResult
    private func finished(_ answer: [String: Any], line: UInt = #line) async throws -> [String: Any] {
        let id = try XCTUnwrap((answer["job"] as? [String: Any])?["id"] as? String ?? (answer["job"] as? [String: Any])?["jobID"] as? String, "\(answer)", line: line)
        for _ in 0..<3 {
            let wait = try await ask(AutomationMethod.jobsWait, ["jobID": id, "timeoutMs": 20_000], line: line)
            if wait["completed"] as? Bool == true { return try XCTUnwrap(wait["job"] as? [String: Any], line: line) }
        }
        XCTFail("The job did not finish", line: line)
        return [:]
    }

    // MARK: Music

    @discardableResult
    private func audio(_ path: String, seconds: Double = 1, tone: Float = 0.1) throws -> URL {
        let url = music.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let frames = AVAudioFrameCount(seconds * 44_100)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        for i in 0..<Int(frames) { buffer.floatChannelData![0][i] = tone * sin(Float(i) * 0.05) }
        try file.write(from: buffer)
        return url
    }

    private func image(_ side: Int, red: CGFloat) throws -> String {
        let context = try XCTUnwrap(CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: red, green: 0.4, blue: 0.2, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        let data = try XCTUnwrap(NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage())).representation(using: .png, properties: [:]))
        return data.base64EncodedString()
    }

    /// A library with three imported songs; their IDs by title.
    private func library(_ mode: MusicLibraryMode = .referenced) async throws -> [String: String] {
        _ = try await host.libraries.create(mode: mode, in: root, name: "L")
        try audio("Amy - Dawn.wav", tone: 0.1)
        try audio("Amy - Noon.wav", tone: 0.2)
        try audio("Ben - Dusk.wav", tone: 0.3)
        let job = try await finished(try await ask(AutomationMethod.libraryImport, ["filePaths": [music.path], "enrichmentPolicy": "migration"]))
        XCTAssertEqual(job["state"] as? String, "completed", "\(job)")
        return try await tracks()
    }

    private func tracks(_ params: [String: Any] = [:]) async throws -> [String: String] {
        let page = try await ask(AutomationMethod.libraryTracks, params)
        return try Dictionary(uniqueKeysWithValues: XCTUnwrap(page["tracks"] as? [[String: Any]]).map { (try XCTUnwrap($0["title"] as? String), try XCTUnwrap($0["id"] as? String)) })
    }

    private func revision(_ id: String) async throws -> String {
        let answer = try await ask(AutomationMethod.metadataGet, ["trackID": id])
        return try XCTUnwrap(answer["revision"] as? String)
    }

    private func record(_ id: String) async throws -> [String: Any] {
        let answer = try await ask(AutomationMethod.metadataGet, ["trackID": id])
        return try XCTUnwrap(answer["track"] as? [String: Any] ?? (answer["tracks"] as? [[String: Any]])?.first, "\(answer)")
    }

    private func queue() async throws -> (ids: [String], revision: String) {
        let answer = try await ask(AutomationMethod.queueGet)
        let ids = answer["trackIDs"] as? [String] ?? (answer["tracks"] as? [[String: Any]])?.compactMap { $0["id"] as? String ?? $0["trackID"] as? String }
        return (try XCTUnwrap(ids, "\(answer)"), try XCTUnwrap(answer["revision"] as? String, "\(answer)"))
    }

    // MARK: Tests

    func testEveryReadingMethodAnswers() async throws {
        try await refused(.libraryNotActive, AutomationMethod.libraryTracks)
        let songs = try await library(), dawn = try XCTUnwrap(songs["Dawn"])
        for method in [AutomationMethod.systemPing, AutomationMethod.systemInfo, AutomationMethod.libraryList, AutomationMethod.libraryTracks, AutomationMethod.libraryStats,
                       AutomationMethod.libraryReport, AutomationMethod.playlistList, AutomationMethod.sourceList, AutomationMethod.sourceConfigExport,
                       AutomationMethod.playbackState, AutomationMethod.queueGet, AutomationMethod.queueUpcoming, AutomationMethod.historyList,
                       AutomationMethod.historyStats, AutomationMethod.jobsList, AutomationMethod.settingsGet, AutomationMethod.settingsSchema,
                       AutomationMethod.audioGet, AutomationMethod.storageInspect, AutomationMethod.storageValidate, AutomationMethod.storageOrphans,
                       AutomationMethod.storageBackupsList, AutomationMethod.diagnosticsHealth, AutomationMethod.metadataExport,
                       AutomationMethod.librarySelectionList, AutomationMethod.completionStatus, AutomationMethod.enrichmentList] {
            try await ask(method)
        }
        for method in [AutomationMethod.metadataGet, AutomationMethod.metadataEmbeddedGet, AutomationMethod.artworkGet, AutomationMethod.lyricsGet,
                       AutomationMethod.enrichmentGet] {
            try await ask(method, ["trackID": dawn])
        }
        for method in [AutomationMethod.filesInspect, AutomationMethod.audioLoudnessGet] { try await ask(method, ["trackIDs": [dawn]]) }
        try await refused(.invalidRequest, AutomationMethod.libraryTracks, ["unknown": 1])
        try await refused(.methodNotFound, "storage.diff")
        let stats = try await ask(AutomationMethod.libraryStats)
        XCTAssertEqual(stats["trackCount"] as? Int, 3, "\(stats)")
    }

    func testAnImportListsItsFilesAndAgainAddsNothing() async throws {
        let songs = try await library()
        XCTAssertEqual(Set(songs.keys), ["Dawn", "Noon", "Dusk"])
        try Data("no audio".utf8).write(to: music.appendingPathComponent("broken.wav"))
        let again = try await finished(try await ask(AutomationMethod.libraryImport, ["filePaths": [music.path], "enrichmentPolicy": "migration"]))
        let job = try XCTUnwrap(again["id"] as? String ?? again["jobID"] as? String)
        let items = try await ask(AutomationMethod.jobsItems, ["jobID": job])
        let states = try XCTUnwrap(items["items"] as? [[String: Any]]).compactMap { $0["state"] as? String }
        XCTAssertEqual(Dictionary(grouping: states) { $0 }.mapValues(\.count), ["skipped": 3, "failed": 1], "\(items)")
        let failed = try await ask(AutomationMethod.jobsItems, ["jobID": job, "state": "failed"])
        XCTAssertEqual(((failed["items"] as? [[String: Any]])?.first?["filePath"] as? String)?.hasSuffix("/Music/broken.wav"), true, "\(failed)")
        let after = try await tracks()
        XCTAssertEqual(after, songs)
    }

    func testARunningJobIsListedUntilAfterItEnds() async throws {
        _ = try await library()
        let (gate, open) = AsyncStream<Void>.makeStream()
        let job = try XCTUnwrap(host.storeSession?.startJob { reporter in
            reporter.recordProgress(completedCount: 1, totalCount: 2, phase: "half way")
            for await _ in gate { break }
        })
        func listed() async throws -> [[String: Any]] {
            let answer = try await ask(AutomationMethod.jobsList)
            return try XCTUnwrap(answer["jobs"] as? [[String: Any]]).filter { ($0["id"] ?? $0["jobID"]) as? String == job.id.uuidString }
        }
        var found: [[String: Any]] = []
        for _ in 0..<50 {
            found = try await listed()
            if found.first?["completedCount"] as? Int == 1 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found.first?["completedCount"] as? Int, 1, "\(found)")
        let health = try await ask(AutomationMethod.diagnosticsHealth)
        XCTAssertEqual((health["checks"] as? [String: Any])?["jobs"] as? String, "running")

        open.finish()
        try await finished(["job": ["id": job.id.uuidString]])
        found = try await listed()
        XCTAssertEqual(found.count, 1, "listed once after it ended")
    }

    func testFiltersAndOrder() async throws {
        let songs = try await library()
        let amy = try await tracks(["filter": ["artistContains": "amy"]])
        XCTAssertEqual(Set(amy.keys), ["Dawn", "Noon"])
        let combined = try await tracks(["filter": ["any": [["titleContains": "dusk"], ["not": ["artistContains": "a"]]]]])
        XCTAssertEqual(Set(combined.keys), ["Dusk"])
        let query = try await tracks(["query": "noon"])
        XCTAssertEqual(query, ["Noon": try XCTUnwrap(songs["Noon"])])
        let page = try await ask(AutomationMethod.libraryTracks, ["sort": [["field": "title", "direction": "desc"]], "limit": 1, "offset": 1])
        XCTAssertEqual((page["tracks"] as? [[String: Any]])?.first?["title"] as? String, "Dusk", "\(page)")
        let revision = try XCTUnwrap(page["revision"] as? String)
        try await ask(AutomationMethod.libraryTracks, ["expectedRevision": revision])
        try await ask(AutomationMethod.metadataPatch, ["trackID": try XCTUnwrap(songs["Noon"]), "patch": ["title": "Midday"]])
        try await refused(.conflict, AutomationMethod.libraryTracks, ["expectedRevision": revision])
    }

    func testMetadataIsWrittenAgainstTheRevisionTheClientSaw() async throws {
        let songs = try await library(), dawn = try XCTUnwrap(songs["Dawn"]), seen = try await revision(dawn)
        try await ask(AutomationMethod.metadataPatch, ["trackID": dawn, "patch": ["title": "Preview"], "dryRun": true])
        var now = try await revision(dawn)
        XCTAssertEqual(now, seen)
        try await ask(AutomationMethod.metadataPatch, ["trackID": dawn, "expectedRevision": seen,
                                                       "patch": ["title": "Sunrise", "album": "Day", "genreTags": ["Jazz"], "releaseDate": "2020-05-01"]])
        let track = try await record(dawn)
        XCTAssertEqual(track["title"] as? String, "Sunrise")
        XCTAssertEqual(track["album"] as? String, "Day")
        now = try await revision(dawn)
        XCTAssertNotEqual(now, seen)
        let late = try await send(AutomationMethod.metadataPatch, ["trackID": dawn, "expectedRevision": seen, "patch": ["title": "Late"]])
        let title = try await record(dawn)["title"] as? String
        XCTAssertEqual(title, "Sunrise", "\(String(describing: late.result))")

        // The album and the artist are things of their own.
        let albums = try await ask(AutomationMethod.metadataGet, ["entityType": "album"])
        let key = try XCTUnwrap((albums["albums"] as? [[String: Any]])?.first { $0["displayTitle"] as? String == "Day" }?["canonicalKey"] as? String, "\(albums)")
        try await ask(AutomationMethod.metadataPatch, ["albumKey": key, "patch": ["description": "About the day"]])
        let album = try await ask(AutomationMethod.metadataGet, ["albumKey": key])
        XCTAssertTrue(String(describing: album).contains("About the day"), "\(album)")
        let artists = try await ask(AutomationMethod.metadataGet, ["entityType": "artist", "query": "Amy"])
        let artist = try XCTUnwrap((artists["artists"] as? [[String: Any]])?.first?["id"] as? String, "\(artists)")
        try await ask(AutomationMethod.metadataPatch, ["artistID": artist, "patch": ["description": "Sings"]])
        let described = try await ask(AutomationMethod.metadataGet, ["artistID": artist])
        XCTAssertTrue(String(describing: described).contains("Sings"), "\(described)")
    }

    func testMetadataTravelsAsADocument() async throws {
        let songs = try await library(), noon = try XCTUnwrap(songs["Noon"])
        try await ask(AutomationMethod.metadataPatch, ["trackID": noon, "patch": ["album": "Day"]])
        var document = try await ask(AutomationMethod.metadataExport, ["trackIDs": [noon]])
        var entries = try XCTUnwrap(document["tracks"] as? [[String: Any]]), fields = try XCTUnwrap(entries[0]["fields"] as? [String: Any])
        fields["album"] = "Night"
        entries[0]["fields"] = fields
        document["tracks"] = entries
        func statuses(_ params: [String: Any]) async throws -> [String] {
            let answer = try await ask(AutomationMethod.metadataImport, params.merging(["document": document]) { first, _ in first })
            return try XCTUnwrap(answer["items"] as? [[String: Any]]).compactMap { $0["status"] as? String }
        }
        // What is there stays unless it may be overwritten.
        var found = try await statuses(["dryRun": true])
        XCTAssertEqual(found, ["unchanged"])
        found = try await statuses(["dryRun": true, "overwriteExistingFields": true])
        XCTAssertEqual(found, ["ready"])
        try requireConfirmations()
        found = try await statuses(["overwriteExistingFields": true, "confirm": true])
        XCTAssertEqual(found, ["updated"])
        let album = try await record(noon)["album"] as? String
        XCTAssertEqual(album, "Night")
        // The document is older than the song now.
        found = try await statuses(["overwriteExistingFields": true, "dryRun": true])
        XCTAssertEqual(found, ["conflict"])
    }

    func testCoversAreReplacedOnlyByLargerOnesForSongs() async throws {
        let songs = try await library(), dawn = try XCTUnwrap(songs["Dawn"])
        func cover() async throws -> String { String(describing: try await ask(AutomationMethod.artworkGet, ["trackID": dawn])["artworks"] ?? "") }
        let before = try await cover()
        try await ask(AutomationMethod.artworkApply, ["trackID": dawn, "imageBase64": try image(64, red: 0.9), "confirm": true])
        let first = try await cover()
        XCTAssertNotEqual(first, before)
        try await ask(AutomationMethod.artworkApply, ["trackID": dawn, "imageBase64": try image(32, red: 0.1), "confirm": true])
        let smaller = try await cover()
        XCTAssertEqual(smaller, first)
        try await ask(AutomationMethod.artworkApply, ["trackID": dawn, "imageBase64": try image(128, red: 0.1), "confirm": true])
        let larger = try await cover()
        XCTAssertNotEqual(larger, first)
    }

    func testLyricsWrittenByAClientAreKept() async throws {
        let songs = try await library(), dawn = try XCTUnwrap(songs["Dawn"])
        let ttml = "<tt xmlns=\"http://www.w3.org/ns/ttml\"><body><div><p begin=\"00:00.000\" end=\"00:01.000\">Hello</p></div></body></tt>"
        try await ask(AutomationMethod.lyricsApply, ["trackID": dawn, "ttmlText": ttml, "dryRun": true])
        var lyrics = try await ask(AutomationMethod.lyricsGet, ["trackID": dawn])
        XCTAssertFalse(String(describing: lyrics).contains("Hello"))
        try await ask(AutomationMethod.lyricsApply, ["trackID": dawn, "ttmlText": ttml, "force": true])
        lyrics = try await ask(AutomationMethod.lyricsGet, ["trackID": dawn])
        XCTAssertTrue(String(describing: lyrics).contains("Hello"), "\(lyrics)")
        let found = try await tracks(["filter": ["hasLyrics": true]])
        XCTAssertEqual(Set(found.keys), ["Dawn"])
    }

    func testPlaylistsTravelAsM3U() async throws {
        let songs = try await library(), dawn = try XCTUnwrap(songs["Dawn"]), noon = try XCTUnwrap(songs["Noon"]), dusk = try XCTUnwrap(songs["Dusk"])
        func list(_ id: String) async throws -> [String] {
            let answer = try await ask(AutomationMethod.playlistGet, ["playlistID": id])
            return try XCTUnwrap(answer["trackIDs"] as? [String], "\(answer)")
        }
        let made = try await ask(AutomationMethod.playlistCreate, ["name": "One"])
        let one = try XCTUnwrap((made["playlist"] as? [String: Any])?["id"] as? String, "\(made)")
        let detail = try await ask(AutomationMethod.playlistGet, ["playlistID": one])
        let seen = try XCTUnwrap((detail["playlist"] as? [String: Any])?["revision"] as? String, "\(detail)")
        try await ask(AutomationMethod.playlistAddTracks, ["playlistID": one, "trackIDs": [dusk, dawn], "expectedRevision": seen])
        try await refused(.conflict, AutomationMethod.playlistAddTracks, ["playlistID": one, "trackIDs": [noon], "expectedRevision": seen])
        var ids = try await list(one)
        XCTAssertEqual(ids, [dusk, dawn])
        try await ask(AutomationMethod.playlistReorder, ["playlistID": one, "trackIDs": [dawn, dusk], "confirm": true])
        ids = try await list(one)
        XCTAssertEqual(ids, [dawn, dusk])

        for withPaths in [false, true] {
            let exported = try await ask(AutomationMethod.playlistExport, ["playlistID": one, "includePaths": withPaths])
            let text = try XCTUnwrap(exported["m3uText"] as? String)
            let copy = try await ask(AutomationMethod.playlistCreate, ["name": "Copy \(withPaths)"])
            let two = try XCTUnwrap((copy["playlist"] as? [String: Any])?["id"] as? String)
            try await ask(AutomationMethod.playlistImport, ["playlistID": two, "m3uText": text])
            ids = try await list(two)
            XCTAssertEqual(ids, [dawn, dusk], text)
        }
        try await ask(AutomationMethod.playlistReplaceTracks, ["playlistID": one, "trackIDs": [noon], "confirm": true])
        ids = try await list(one)
        XCTAssertEqual(ids, [noon])
        let selection = try await ask(AutomationMethod.librarySelectionCreate, ["filter": ["artistContains": "Amy"], "name": "Amy"])
        let picked = try XCTUnwrap((selection["selection"] as? [String: Any])?["id"] as? String, "\(selection)")
        try await ask(AutomationMethod.playlistAddSelection, ["playlistID": one, "selectionID": picked])
        ids = try await list(one)
        XCTAssertEqual(Set(ids), [noon, dawn])
        try await refused(.invalidRequest, AutomationMethod.playlistAddTracks, ["playlistID": one, "trackIDs": [UUID().uuidString]])
    }

    /// Two songs of the queue can be separate objects of one song: a change to
    /// it once stopped the App.
    func testASongQueuedAsTwoObjectsIsRefreshed() async throws {
        let songs = try await library(), dawn = try XCTUnwrap(songs["Dawn"])
        let session = try XCTUnwrap(host.storeSession), playback = try XCTUnwrap(session.playback)
        let first = try await playback.tracks([dawn], session: session), second = try await playback.tracks([dawn], session: session)
        playback.playerViewModel.updateQueueTracks(first + second)
        try await ask(AutomationMethod.metadataPatch, ["trackID": dawn, "patch": ["title": "Daybreak"], "expectedRevision": try await revision(dawn)])
        for _ in 0..<100 where (first + second).contains(where: { $0.title != "Daybreak" }) { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual((first + second).map(\.title), ["Daybreak", "Daybreak"])
    }

    func testTheQueueFollowsItsRevision() async throws {
        let songs = try await library(), dawn = try XCTUnwrap(songs["Dawn"]), noon = try XCTUnwrap(songs["Noon"]), dusk = try XCTUnwrap(songs["Dusk"])
        try await ask(AutomationMethod.queueReplace, ["trackIDs": [dawn, noon]])
        let first = try await queue()
        XCTAssertEqual(first.ids, [dawn, noon])
        try await ask(AutomationMethod.queueEnqueue, ["trackIDs": [dusk], "expectedRevision": first.revision])
        let second = try await queue()
        XCTAssertEqual(second.ids, [dawn, noon, dusk])
        try await refused(.conflict, AutomationMethod.queueRemove, ["trackIDs": [dawn], "expectedRevision": first.revision])
        try await ask(AutomationMethod.queueRemove, ["trackIDs": [noon]])
        let third = try await queue()
        XCTAssertEqual(third.ids, [dawn, dusk])
    }

    func testHistoryListsAndClears() async throws {
        let songs = try await library(), dawn = try XCTUnwrap(songs["Dawn"])
        try await host.storeSession?.write {
            for at in 1...3 { _ = try await $0.recordPlaybackEvent(PlaybackEventInput(trackID: dawn, playedAt: Int64(at) * 1000, playedMs: 900, durationMs: 1000, outcome: "completed")) }
        }
        let list = try await ask(AutomationMethod.historyList, ["limit": 2])
        XCTAssertEqual(list["total"] as? Int, 3, "\(list)")
        let revision = try XCTUnwrap(list["revision"] as? String)
        try await ask(AutomationMethod.historyList, ["trackID": dawn, "expectedRevision": revision])
        try requireConfirmations()
        try await ask(AutomationMethod.historyClear, ["confirm": true])
        try await refused(.conflict, AutomationMethod.historyList, ["expectedRevision": revision])
        let after = try await ask(AutomationMethod.historyList)
        XCTAssertEqual(after["total"] as? Int, 0)
    }

    func testFilesInPlaceAreRenamedAndFollowed() async throws {
        let songs = try await library(), dawn = try XCTUnwrap(songs["Dawn"]), dusk = try XCTUnwrap(songs["Dusk"])
        try await ask(AutomationMethod.metadataPatch, ["trackID": dawn, "patch": ["title": "Mine"]])
        try requireConfirmations()
        try await grant(.filesWrite, .filesDelete)
        try await ask(AutomationMethod.filesRename, ["operations": [["trackID": dawn, "name": "Renamed.wav"]], "confirm": true])
        XCTAssertTrue(FileManager.default.fileExists(atPath: music.appendingPathComponent("Renamed.wav").path))
        // The same song, with what the listener wrote.
        var now = try await tracks()
        XCTAssertEqual(now["Mine"], dawn)
        XCTAssertEqual(now.count, 3)
        let facts = try await ask(AutomationMethod.filesInspect, ["trackIDs": [dawn]])
        XCTAssertTrue(String(describing: facts).contains("Renamed.wav"), "\(facts)")

        try await ask(AutomationMethod.filesDelete, ["trackIDs": [dusk], "dryRun": true])
        XCTAssertTrue(FileManager.default.fileExists(atPath: music.appendingPathComponent("Ben - Dusk.wav").path))
        now = try await tracks()
        XCTAssertEqual(now["Dusk"], dusk)
    }

    func testAManagedLibraryKeepsItsFilesToItself() async throws {
        let songs = try await library(.managed), dawn = try XCTUnwrap(songs["Dawn"])
        try await grant(.filesWrite, .filesDelete)
        try await refused(.invalidRequest, AutomationMethod.filesRename, ["operations": [["trackID": dawn, "name": "X.wav"]], "dryRun": true])
        try await refused(.invalidRequest, AutomationMethod.filesDelete, ["trackIDs": [dawn], "dryRun": true])
        let sources = try await ask(AutomationMethod.sourceList)
        XCTAssertEqual((sources["sources"] as? [Any])?.count, 0)
    }

    func testSourcesAreRefreshedAndReleased() async throws {
        _ = try await library()
        let sources = try await ask(AutomationMethod.sourceList)
        let source = try XCTUnwrap((sources["sources"] as? [[String: Any]])?.first?["id"] as? String, "\(sources)")
        try audio("Cat - New.wav", tone: 0.4)
        let refresh = try await ask(AutomationMethod.sourceRefresh, ["sourceID": source])
        if refresh["job"] is [String: Any] { try await finished(refresh) }
        let now = try await tracks(["sourceID": source])
        XCTAssertEqual(Set(now.keys), ["Dawn", "Noon", "Dusk", "New"])
        try await ask(AutomationMethod.sourceRename, ["sourceID": source, "displayName": "Mine"])
        try await refused(.authorizationRequired, AutomationMethod.sourceRemove, ["id": source])
        try requireConfirmations()
        try await ask(AutomationMethod.sourceRemove, ["id": source, "confirm": true])
        XCTAssertTrue(FileManager.default.fileExists(atPath: music.appendingPathComponent("Amy - Dawn.wav").path))
        let left = try await tracks()
        XCTAssertTrue(left.isEmpty, "\(left)")
    }

    func testAPlaylistFollowsAndLeavesASource() async throws {
        try audio("Set/Cat - Night.wav", tone: 0.4)
        let songs = try await library(), dawn = try XCTUnwrap(songs["Dawn"]), night = try XCTUnwrap(songs["Night"])
        let sources = try await ask(AutomationMethod.sourceList)
        let source = try XCTUnwrap((sources["sources"] as? [[String: Any]])?.first?["id"] as? String)
        let created = try await ask(AutomationMethod.playlistCreate, ["name": "P"])
        let playlist = try XCTUnwrap((created["playlist"] as? [String: Any])?["id"] as? String, "\(created)")
        try await ask(AutomationMethod.playlistAddTracks, ["playlistID": playlist, "trackIDs": [dawn]])
        func shown() async throws -> (tracks: Set<String>, bindings: [[String: Any]]) {
            let answer = try await ask(AutomationMethod.playlistGet, ["playlistID": playlist])
            return (Set(try XCTUnwrap(answer["trackIDs"] as? [String])), try XCTUnwrap(answer["bindings"] as? [[String: Any]]))
        }

        // One folder of the source.
        let folder: [String: Any] = ["sourceID": source, "playlistID": playlist, "relativePath": "Set"]
        let preview = try await ask(AutomationMethod.sourceBindPlaylist, folder.merging(["dryRun": true]) { $1 })
        XCTAssertTrue((preview["message"] as? String)?.contains("1 Track(s) would join") == true, "\(preview)")
        try await ask(AutomationMethod.sourceBindPlaylist, folder)
        var now = try await shown()
        XCTAssertEqual(now.tracks, [dawn, night])
        XCTAssertEqual(now.bindings.first?["relativePath"] as? String, "Set")
        XCTAssertEqual(now.bindings.first?["sourceID"] as? String, source)
        let leaving = try await ask(AutomationMethod.sourceUnbindPlaylist, folder.merging(["dryRun": true]) { $1 })
        XCTAssertTrue((leaving["message"] as? String)?.contains("1 Track(s) only") == true, "\(leaving)")
        try await ask(AutomationMethod.sourceUnbindPlaylist, folder)
        now = try await shown()
        XCTAssertEqual(now.tracks, [dawn])
        XCTAssertTrue(now.bindings.isEmpty)

        // The whole source, and its songs stay.
        try await ask(AutomationMethod.sourceBindPlaylist, ["sourceID": source, "playlistID": playlist])
        now = try await shown()
        XCTAssertEqual(now.tracks, Set(songs.values))
        try await ask(AutomationMethod.sourceUnbindPlaylist, ["bindingID": try XCTUnwrap(now.bindings.first?["id"] as? String), "keepTracks": true])
        now = try await shown()
        XCTAssertEqual(now.tracks, Set(songs.values))
        XCTAssertTrue(now.bindings.isEmpty)
        try await refused(.invalidRequest, AutomationMethod.sourceUnbindPlaylist, ["sourceID": source, "playlistID": playlist])
    }

    func testAMovedFolderIsReconnected() async throws {
        let songs = try await library()
        let sources = try await ask(AutomationMethod.sourceList)
        let source = try XCTUnwrap((sources["sources"] as? [[String: Any]])?.first?["id"] as? String)
        try requireConfirmations()
        let moved = root.appendingPathComponent("Moved", isDirectory: true)
        try FileManager.default.moveItem(at: music, to: moved)
        try await ask(AutomationMethod.sourceReconnect, ["sourceID": source, "path": moved.path, "dryRun": true])
        try await ask(AutomationMethod.sourceReconnect, ["sourceID": source, "path": moved.path])
        let after = try await tracks(["filter": ["availability": "available"]])
        XCTAssertEqual(after, songs)
        let empty = root.appendingPathComponent("Empty", isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        try await refused(.authorizationRequired, AutomationMethod.sourceReconnect, ["sourceID": source, "path": empty.path])
        try FileManager.default.moveItem(at: moved, to: music)
    }

    func testASongIsPointedAtItsFile() async throws {
        let songs = try await library(), dawn = try XCTUnwrap(songs["Dawn"])
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: music, includingPropertiesForKeys: nil).first { $0.lastPathComponent.contains("Dawn") })
        try requireConfirmations()
        try await ask(AutomationMethod.metadataPatch, ["trackID": dawn, "patch": ["title": "Mine", "trackNumber": 3, "discNumber": 2]])
        try await refused(.invalidRequest, AutomationMethod.metadataPatch, ["trackID": dawn, "patch": ["trackNumber": 1.5]])
        let away = root.appendingPathComponent("Away", isDirectory: true)
        try FileManager.default.createDirectory(at: away, withIntermediateDirectories: true)
        let moved = away.appendingPathComponent("Elsewhere.wav")
        try FileManager.default.moveItem(at: file, to: moved)
        try await ask(AutomationMethod.filesRelocate, ["trackID": dawn, "path": moved.path, "dryRun": true])
        try await refused(.conflict, AutomationMethod.filesRelocate, ["trackID": dawn, "path": moved.path, "expectedRevision": "v1-0"])
        try await ask(AutomationMethod.filesRelocate, ["trackID": dawn, "path": moved.path])
        let facts = try await ask(AutomationMethod.filesInspect, ["trackIDs": [dawn]])
        XCTAssertTrue(String(describing: facts).contains("Elsewhere.wav"), "\(facts)")
        let page = try await ask(AutomationMethod.libraryTracks, ["filter": ["ids": [dawn]]])
        let track = try XCTUnwrap((page["tracks"] as? [[String: Any]])?.first { $0["id"] as? String == dawn }, "\(page)")
        XCTAssertEqual(track["title"] as? String, "Mine")
        XCTAssertEqual(track["trackNumber"] as? Int, 3)
        XCTAssertEqual(track["discNumber"] as? Int, 2)
        XCTAssertEqual(track["availability"] as? String, "available")
    }

    func testListsAreSortedFromOutside() async throws {
        let songs = try await library(), dawn = try XCTUnwrap(songs["Dawn"]), noon = try XCTUnwrap(songs["Noon"]), dusk = try XCTUnwrap(songs["Dusk"])
        try await ask(AutomationMethod.libraryOrderSet, ["scope": "allSongs", "sortKey": "title", "direction": "ascending"])
        var order = try await ask(AutomationMethod.libraryOrderGet, ["scope": "allSongs"])
        XCTAssertEqual(order["sortKey"] as? String, "title")
        XCTAssertEqual(order["direction"] as? String, "ascending")
        try await refused(.invalidRequest, AutomationMethod.libraryOrderSet, ["scope": "allSongs", "itemIDs": [dawn]])
        try await refused(.invalidRequest, AutomationMethod.libraryOrderSet, ["scope": "allAlbums", "sortKey": "nothing"])
        try await refused(.invalidRequest, AutomationMethod.libraryOrderSet, ["scope": "allAlbums", "useCatalog": true])

        let created = try await ask(AutomationMethod.playlistCreate, ["name": "P"])
        let playlist = try XCTUnwrap((created["playlist"] as? [String: Any])?["id"] as? String)
        try await ask(AutomationMethod.playlistAddTracks, ["playlistID": playlist, "trackIDs": [dawn, noon, dusk]])
        let before = try await ask(AutomationMethod.libraryOrderGet, ["playlistID": playlist])
        try await refused(.invalidRequest, AutomationMethod.libraryOrderSet, ["playlistID": playlist, "itemIDs": [dusk]])
        try await ask(AutomationMethod.libraryOrderSet, ["playlistID": playlist, "itemIDs": [dusk, dawn, noon], "expectedRevision": try XCTUnwrap(before["revision"] as? String)])
        order = try await ask(AutomationMethod.libraryOrderGet, ["playlistID": playlist])
        XCTAssertEqual(order["sortKey"] as? String, "custom")
        XCTAssertEqual(order["itemIDs"] as? [String], [dusk, dawn, noon])
        try await refused(.conflict, AutomationMethod.libraryOrderSet, ["playlistID": playlist, "sortKey": "title", "expectedRevision": try XCTUnwrap(before["revision"] as? String)])

        // A custom order has a direction too.
        let direction = try XCTUnwrap(order["direction"] as? String)
        order = try await ask(AutomationMethod.libraryOrderSet, ["playlistID": playlist, "direction": direction == "ascending" ? "descending" : "ascending"])
        XCTAssertEqual(order["itemIDs"] as? [String], [noon, dawn, dusk])

        // The window follows.
        let browse = try XCTUnwrap(host.storeSession?.browse)
        try await ask(AutomationMethod.libraryOrderSet, ["scope": "allPlaylists", "itemIDs": [playlist]])
        XCTAssertEqual(browse.collectionOrders.playlists.sort, .custom)
        try await ask(AutomationMethod.libraryOrderSet, ["scope": "allArtists", "sortKey": "trackCount", "direction": "descending"])
        XCTAssertEqual(browse.collectionOrders.artists, CollectionOrder(sort: .trackCount, ascending: false))
    }

    func testTheLibrarysOwnSwitches() async throws {
        _ = try await library()
        let session = try XCTUnwrap(host.storeSession)
        try await ask(AutomationMethod.settingsPatch, ["values": ["automaticScanEnabled": false, "automaticBackupEnabled": false]])
        XCTAssertEqual(session.sync?.isAutomatic, false)
        let state = try await session.read { try $0.automaticBackup() }
        XCTAssertEqual(state, .off)
        let answer = try await ask(AutomationMethod.settingsGet)
        XCTAssertEqual((answer["values"] as? [String: Any])?["automaticBackupEnabled"] as? Bool, false, "\(answer)")
        try await ask(AutomationMethod.settingsPatch, ["values": ["automaticScanEnabled": true, "automaticBackupEnabled": true]])
        XCTAssertEqual(session.sync?.isAutomatic, true)
        try await refused(.invalidRequest, AutomationMethod.settingsPatch, ["values": ["automaticBackupEnabled": "yes"]])
    }

    func testAPlaylistCoverIsDrawnOnRequest() async throws {
        let songs = try await library(), dawn = try XCTUnwrap(songs["Dawn"])
        try await ask(AutomationMethod.artworkApply, ["trackID": dawn, "imageBase64": try image(128, red: 0.9), "confirm": true])
        let created = try await ask(AutomationMethod.playlistCreate, ["name": "P"])
        let playlist = try XCTUnwrap((created["playlist"] as? [String: Any])?["id"] as? String)
        try await ask(AutomationMethod.playlistAddTracks, ["playlistID": playlist, "trackIDs": [dawn]])
        try await ask(AutomationMethod.artworkApply, ["playlistID": playlist, "generate": true, "confirm": true])
        let cover = try await ask(AutomationMethod.artworkGet, ["playlistID": playlist])
        XCTAssertEqual((cover["artworks"] as? [[String: Any]])?.first?["available"] as? Bool, true, "\(cover)")
        try await refused(.invalidRequest, AutomationMethod.artworkApply, ["trackID": dawn, "generate": true, "confirm": true])
    }

    func testNothingIsRetainedInANewLibrary() async throws {
        let songs = try await library(), dawn = try XCTUnwrap(songs["Dawn"])
        let preview = try await ask(AutomationMethod.metadataReleaseRetained, ["library": true, "dryRun": true])
        XCTAssertEqual(preview["releasedCount"] as? Int, 0, "\(preview)")
        try await refused(.invalidRequest, AutomationMethod.metadataReleaseRetained, ["trackID": dawn, "library": true])
        try await refused(.invalidRequest, AutomationMethod.metadataReleaseRetained)
        let released = try await ask(AutomationMethod.metadataReleaseRetained, ["trackID": dawn])
        XCTAssertEqual(released["applied"] as? Bool, false, "\(released)")
    }

    func testBackupsRestoreTheLibrary() async throws {
        let songs = try await library(), dawn = try XCTUnwrap(songs["Dawn"])
        try requireConfirmations()
        try await grant(.storageWrite)
        let made = try await ask(AutomationMethod.storageBackup)
        if made["job"] is [String: Any] { try await finished(made) }
        try await ask(AutomationMethod.metadataPatch, ["trackID": dawn, "patch": ["title": "Changed"]])
        let list = try await ask(AutomationMethod.storageBackupsList)
        let name = try XCTUnwrap((list["backups"] as? [[String: Any]])?.first?["name"] as? String, "\(list)")
        try await refused(.authorizationRequired, AutomationMethod.storageRestore, ["name": name])
        try await ask(AutomationMethod.storageRestore, ["name": name, "confirm": true])
        let now = try await tracks()
        XCTAssertEqual(now["Dawn"], dawn)
        try await ask(AutomationMethod.storageBackupsDelete, ["name": name, "confirm": true])
        try await ask(AutomationMethod.storageRepair)
    }

    func testTheWholeLibraryIsExported() async throws {
        _ = try await library()
        let preview = try await ask(AutomationMethod.libraryBundleExport, ["dryRun": true])
        XCTAssertEqual(preview["trackCount"] as? Int, 3)
        try requireConfirmations()
        let answer = try await ask(AutomationMethod.libraryBundleExport, ["confirm": true])
        let folder = URL(fileURLWithPath: try XCTUnwrap(answer["outputDirectory"] as? String))
        defer { try? FileManager.default.removeItem(at: folder) }
        let job = try await finished(answer)
        XCTAssertEqual(job["state"] as? String, "completed", "\(job)")
        let names = try XCTUnwrap(FileManager.default.enumerator(atPath: folder.path)).compactMap { $0 as? String }
        XCTAssertEqual(names.filter { $0.hasSuffix(".wav") }.count, 3, "\(names)")
        XCTAssertTrue(names.contains { $0.hasSuffix("/library.json") || $0 == "library.json" }, "\(names)")
    }

    func testLibrariesAreMadeSwitchedAndRemoved() async throws {
        _ = try await library()
        let first = try XCTUnwrap(host.storeSession?.context.id.uuidString)
        try await refused(.authorizationRequired, AutomationMethod.libraryCreate, ["mode": "managed", "displayName": "Second"])
        try requireConfirmations()
        try await grant(.libraryDelete)
        let parent = root.appendingPathComponent("Others")
        let made = try await ask(AutomationMethod.libraryCreate, ["mode": "managed", "displayName": "Second", "parentPath": parent.path, "confirm": true])
        let second = try XCTUnwrap(made["libraryID"] as? String, "\(made)")
        XCTAssertEqual(host.storeSession?.context.id.uuidString, second)
        let empty = try await tracks()
        XCTAssertTrue(empty.isEmpty)
        try await ask(AutomationMethod.libraryRename, ["libraryID": second, "displayName": "Renamed"])
        try await ask(AutomationMethod.librarySwitch, ["libraryID": first, "confirm": true])
        let songs = try await tracks()
        XCTAssertEqual(songs.count, 3)
        let list = try await ask(AutomationMethod.libraryList)
        XCTAssertTrue(String(describing: list).contains("Renamed"), "\(list)")
        libraryIDs.insert(second)
        try await ask(AutomationMethod.libraryRemove, ["libraryID": second, "confirm": true])
        XCTAssertEqual(host.libraries.libraries.map(\.id), [first])
        XCTAssertFalse(FileManager.default.fileExists(atPath: parent.appendingPathComponent("Second").path))
        XCTAssertEqual(host.storeSession?.context.id.uuidString, first)
    }

    func testAnOldLibraryIsUpgradedFromOutside() async throws {
        let old = root.appendingPathComponent("Old Library", isDirectory: true), id = UUID().uuidString
        libraryIDs.insert(id)
        func write(_ path: String, _ json: Any) throws {
            let url = old.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: json).write(to: url)
        }
        try write("library.json", ["schemaVersion": 1, "libraryID": id, "mode": "managed", "displayName": "Old"])
        try write("Playlists/P1.json", ["id": "P1", "name": "Mix", "items": []])
        try JSONSerialization.data(withJSONObject: ["libraries": [["id": id, "displayName": "Old", "lastKnownPath": old.path]]])
            .write(to: root.appendingPathComponent("Old.json"))

        let status = try await ask(AutomationMethod.libraryMigrationStatus)
        XCTAssertEqual((status["libraries"] as? [[String: Any]])?.first?["state"] as? String, "required", "\(status)")
        let list = try await ask(AutomationMethod.libraryList)
        XCTAssertEqual(((list["libraries"] as? [[String: Any]])?.first?["migration"] as? String), "required", "\(list)")
        let preview = try await ask(AutomationMethod.libraryMigrationStart, ["dryRun": true])
        XCTAssertEqual((preview["run"] as? [String: Any])?["phase"] as? String, "ready", "\(preview)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Muci Library - Old.muci-migrating").path))
        try await refused(.authorizationRequired, AutomationMethod.libraryMigrationStart, ["libraryID": id])
        try requireConfirmations()
        try await ask(AutomationMethod.libraryMigrationStart, ["libraryID": id, "confirm": true])
        for _ in 0..<200 where host.storeSession == nil { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(host.storeSession?.context.id.uuidString, id)
        let done = try await ask(AutomationMethod.libraryMigrationStatus)
        XCTAssertEqual((done["run"] as? [String: Any])?["phase"] as? String, "finished", "\(done)")
        let report = try await ask(AutomationMethod.libraryMigrationReport)
        XCTAssertNotNil(report["checks"], "\(report)")
    }

    func testABatchRunsAsOneJob() async throws {
        let songs = try await library(), dawn = try XCTUnwrap(songs["Dawn"]), noon = try XCTUnwrap(songs["Noon"])
        let answer = try await ask(AutomationMethod.operationsBatch, ["operations": [
            ["method": AutomationMethod.metadataPatch, "params": ["trackID": dawn, "patch": ["title": "First"]]],
            ["method": AutomationMethod.metadataPatch, "params": ["trackID": noon, "patch": ["title": "Second"]]],
        ]])
        try await finished(answer)
        let now = try await tracks()
        XCTAssertEqual(Set(now.keys), ["First", "Second", "Dusk"])
    }

    func testPlayOnAnEmptyQueueTakesTheLibrary() async throws {
        let songs = try await library()
        let coordinator = try XCTUnwrap(host.playbackCoordinator)
        coordinator.setVolume(0)
        try await ask(AutomationMethod.playbackToggle)
        var queued: [String] = []
        let deadline = Date(timeIntervalSinceNow: 5)
        while queued.count < 3, Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
            queued = try await queue().ids
        }
        XCTAssertEqual(Set(queued), Set(songs.values))
        coordinator.pause()
    }
}
