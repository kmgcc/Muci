import Foundation
import GRDB
import Testing
@testable import MuciLibraryStore
@testable import MuciSync

/// Breaks off now and then, before the service has the request or after it
/// has answered.
private actor BrokenLine: DeviceSyncService {
    private let service: any DeviceSyncService
    private var noise: UInt64
    var isBroken = true

    init(_ service: any DeviceSyncService, seed: UInt64) {
        self.service = service
        noise = seed
    }

    func repair() { isBroken = false }

    private func pass() throws {
        guard isBroken else { return }
        noise = noise &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        if (noise >> 33) % 6 == 0 { throw DeviceSyncProblem.unreachable }
    }

    private func through<Value: Sendable>(_ body: @Sendable (any DeviceSyncService) async throws -> Value) async throws -> Value {
        try pass()
        let value = try await body(service)
        try pass()
        return value
    }

    func changes(after position: Int64, epoch: String?, full: Bool) async throws -> DeviceSyncPage { try await through { try await $0.changes(after: position, epoch: epoch, full: full) } }
    func send(_ changes: [DeviceSyncChange], epoch: String) async throws -> [DeviceSyncAnswer] { try await through { try await $0.send(changes, epoch: epoch) } }
    func file(_ hash: String) async throws -> Data { try await through { try await $0.file(hash) } }
    func file(_ hash: String, to place: URL) async throws { try await through { try await $0.file(hash, to: place) } }
    func sendFile(_ hash: String, _ content: DeviceSyncContent) async throws { try await through { try await $0.sendFile(hash, content) } }
}

@Suite struct DeviceSyncTroubleTests {
    /// Every kind changes on both Macs while the line keeps breaking.
    @Test(arguments: 1...4) func aBrokenLineLosesAndDoublesNothing(seed: UInt64) async throws {
        let connections = try await Services.make(2)
        let lines = connections.enumerated().map { BrokenLine($1.0, seed: seed &* 7919 &+ UInt64($0)) }
        var macs: [Mac] = []
        for (line, connection) in zip(lines, connections) { macs.append(try await Mac((line, connection.epoch), songs: 1...12)) }
        let (a, b) = (macs[0], macs[1])
        var failures = 0, heard = 0
        for round in 1...12 {
            for (index, mac) in macs.enumerated() {
                let song = (round * 5 + index * 3) % 12 + 1, track = try mac.track(song), time = Int64(round * 1000 + index)
                var details = PlaybackEventDetails()
                details.remote = .init(serverID: try mac.server, itemID: "\(song)")
                try await mac.store.updateStats([track], event: PlaybackEventInput(trackID: track, playedAt: time, playedMs: 1000, durationMs: 2000, outcome: "completed",
                                                                                details: details)) { $1.playCount += 1; $1.totalPlayedMs += 1000 }
                heard += 1
                try await mac.setTitle(song, "T\(round)\(index)", at: time)
                try await mac.store.setLyrics(mac.track(song % 12 + 1), format: .ttml, text: "L\(round)\(index)", source: .user(at: time))
                if round % 4 == index { try await mac.store.setLike([track], .disliked) }
                if round % 3 == 0 { try await mac.store.setCustomOrder(OrderScope(type: "allSongs"), itemIDs: (0..<12).map { try mac.track(($0 * 5 + round + index) % 12 + 1) }) }
                if round == 5 + index { try await mac.store.linkRecording([mac.track(index * 2 + 1), mac.track(index * 2 + 2)]) }
                do { try await mac.sync() } catch DeviceSyncProblem.unreachable { failures += 1 }
            }
        }
        #expect(failures > 2)
        for line in lines { await line.repair() }
        try await settle(a, b)
        let counts = try await b.store.pool.read { try Int.fetchAll($0, sql: "SELECT sum(play_count) FROM track_stats UNION ALL SELECT count(*) FROM playback_event") }
        #expect(counts == [heard, heard])
    }

    /// Run by hand: `MUCI_SYNC_LARGE=10000`.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MUCI_SYNC_LARGE"] != nil)) func aLargeLibrary() async throws {
        let count = Int(ProcessInfo.processInfo.environment["MUCI_SYNC_LARGE"]!)!, songs = 1...count
        let connections = try await Services.make(2), clock = ContinuousClock()
        let a = try await Mac(connections[0], songs: songs), b = try await Mac(connections[1], songs: songs)
        try await a.store.pool.write { db in
            let found = try Row.fetchAll(db, sql: "SELECT t.id, ml.remote_item_id AS item, ml.server_id AS server FROM track t JOIN media_location ml USING (media_asset_id)")
            for (index, row) in found.enumerated() {
                let track: String = row["id"]
                try db.execute(sql: "INSERT INTO track_stats (track_id, play_count, total_played_ms, last_played_at) VALUES (?, ?, 1000, 5)", arguments: [track, index % 9 + 1])
                try db.execute(sql: "INSERT INTO playback_event (event_uuid, track_id, server_id, remote_item_id, played_at, played_ms, title) VALUES (?, ?, ?, ?, ?, 1000, 'T')",
                               arguments: [UUID().uuidString, track, row["server"], row["item"], index])
            }
        }
        let tracks = try songs.map { try a.track($0) }
        try await a.store.setTrackMetadata(tracks, [.language: .text("ja")], source: .user(at: 1000))
        try await a.store.setCustomOrder(OrderScope(type: "allSongs"), itemIDs: tracks.reversed())
        func measured(_ name: String, _ body: () async throws -> some Any) async throws {
            var result: Any?
            let time = try await clock.measure { result = try await body() }
            print("LARGE \(name): \(time) \(result!)")
        }
        func outlook(_ mac: Mac) async throws -> DeviceSyncOutlook { try await DeviceSyncRound("S", in: mac.store, with: mac.service) { _ in false }.outlook() }
        /// The service may be restarted on the way.
        func persistently(_ mac: Mac) async throws -> (DeviceSyncRound.Report, breaks: Int) {
            for breaks in 0..<100 {
                do { return (try await mac.sync(), breaks) } catch DeviceSyncProblem.unreachable { try await Task.sleep(for: .milliseconds(200)) }
            }
            throw DeviceSyncProblem.unreachable
        }
        try await measured("outlook before sending") { try await outlook(a) }
        try await measured("first sending") { try await persistently(a) }
        try await measured("outlook before receiving") { (try? await outlook(b)) as Any }
        try await measured("first receiving") { try await persistently(b) }
        try await measured("second") { try await b.sync() }
        try await measured("idle") { try await b.sync() }
        try await b.store.compareAllForDeviceSync("S")
        try await measured("compare all") { try await b.sync() }
        try await a.sync()
        #expect(try a.everything() == b.everything())
        #expect(try await b.store.pool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM playback_event WHERE track_id IS NOT NULL") } == count)
    }
}
