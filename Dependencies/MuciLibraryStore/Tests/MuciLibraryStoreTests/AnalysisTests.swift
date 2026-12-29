import Foundation
import GRDB
import Testing
@testable import MuciLibraryStore

/// D11: results keyed by asset and segment, invalidated by input identity
/// and algorithm version, kept until recomputed; alignment per video.
@Suite struct AnalysisTests {
    typealias Fixture = CommandTests.Fixture

    func locate(_ f: Fixture, asset: String, size: Int64 = 100, mtime: Int64 = 7) async throws {
        try await f.store.pool.write { db in
            try db.execute(sql: """
                INSERT INTO media_location (id, media_asset_id, kind, relative_path, is_primary, availability, size, mtime_ns)
                VALUES (?, ?, 'referenced', ?, 1, 'available', ?, ?)
                """, arguments: [UUID().uuidString, asset, asset, size, mtime])
        }
    }

    func waiting(_ f: Fixture, _ version: Int, expecting: [String: Int] = [:]) throws -> [AnalysisTarget] {
        try f.store.analysisBacklog(AnalysisStandard(kind: "loudness", version: version, expecting: expecting), job: .analyzeLoudness, limit: 50).items.map(\.target)
    }

    @Test func analysisGoesStaleOnNewInputOrAlgorithm() async throws {
        let f = try Fixture()
        let id = try await f.track("T", asset: "a")
        try await locate(f, asset: "a")
        #expect(try f.store.analysis(trackID: id, kind: "loudness", currentVersion: 3) == .missing)
        #expect(try waiting(f, 3).map(\.assetID) == ["a"])

        let target = try #require(try f.store.analysisTarget(trackID: id))
        #expect(try f.store.recordAnalysis(target, kind: "loudness", algorithmVersion: 3, values: Data([1])))
        #expect(try f.store.analysis(trackID: id, kind: "loudness", currentVersion: 3).record?.values == Data([1]))
        #expect(try waiting(f, 3).isEmpty)
        if case .stale(_, .algorithm) = try f.store.analysis(trackID: id, kind: "loudness", currentVersion: 4) {} else { Issue.record("not stale") }

        // The file changed: the old value stays readable but is stale.
        try await f.store.pool.write { db in try db.execute(sql: "UPDATE media_location SET mtime_ns = 8 WHERE media_asset_id = 'a'") }
        let state = try f.store.analysis(trackID: id, kind: "loudness", currentVersion: 3)
        #expect(state == .stale(AnalysisRecord(kind: "loudness", algorithmVersion: 3, values: Data([1]), analyzedAt: state.record?.analyzedAt), .input))
        // A result computed from the old file is refused.
        #expect(try !f.store.recordAnalysis(target, kind: "loudness", algorithmVersion: 3, values: Data([2])))

        // Undecodable as it is now: not tried again until the file changes.
        let work = try #require(try waiting(f, 3).first)
        let job = try #require(try f.store.claimJob(.analyzeLoudness, for: work.job, generation: "g", payload: work.inputKey))
        #expect(try waiting(f, 3).isEmpty)
        #expect(try f.store.failJob(job.id, generation: "g", error: "undecodable", retryable: false) == .gaveUp)
        #expect(try waiting(f, 3).isEmpty)
        #expect(try f.store.analysisBacklog(AnalysisStandard(kind: "loudness", version: 3), job: .analyzeLoudness, limit: 5).failed == 1)
        try await f.store.pool.write { db in try db.execute(sql: "UPDATE media_location SET mtime_ns = 9 WHERE media_asset_id = 'a'") }
        #expect(try waiting(f, 3).map(\.assetID) == ["a"])
    }

    @Test func resultsMadeWithOtherSettingsAreRedone() async throws {
        let f = try Fixture()
        let id = try await f.track("T", asset: "a")
        try await locate(f, asset: "a")
        let target = try #require(try f.store.analysisTarget(trackID: id))
        try f.store.recordAnalysis(target, kind: "loudness", algorithmVersion: 1, values: Data(#"{"rule": 2}"#.utf8))
        #expect(!target.isRemote)
        #expect(try waiting(f, 1, expecting: ["$.rule": 2]).isEmpty)
        #expect(try waiting(f, 1, expecting: ["$.rule": 3]).count == 1)
        #expect(try waiting(f, 1, expecting: ["$.other": 3]).isEmpty)
    }

    @Test func resultsWithNothingInThemCountAsFailed() async throws {
        let f = try Fixture()
        let silent = try await f.track("Silent", asset: "a"), broken = try await f.track("Broken", asset: "b"), next = try await f.track("Next", asset: "c")
        for asset in ["a", "b", "c"] { try await locate(f, asset: asset) }
        let standard = AnalysisStandard(kind: "loudness", version: 1, requiring: ["$.usable"])
        func backlog(first: [String] = []) throws -> Backlog<AnalysisWork> {
            try f.store.analysisBacklog(standard, job: .analyzeLoudness, first: first, limit: 10)
        }
        // The song about to play comes first.
        #expect(try backlog(first: [next]).items.first?.trackID == next)
        try f.store.recordAnalysis(try #require(try f.store.analysisTarget(trackID: silent)), kind: "loudness", algorithmVersion: 1, values: Data(#"{"usable":false}"#.utf8))
        let work = try #require(try backlog().items.first { $0.trackID == broken }).target
        let job = try #require(try f.store.claimJob(.analyzeLoudness, for: work.job, generation: "g", payload: work.inputKey))
        try f.store.failJob(job.id, generation: "g", error: "unreadable")
        let now = try backlog()
        #expect(now.items.map(\.trackID) == [next] && now.failed == 2)
        let failures = try f.store.analysisFailures(standard, job: .analyzeLoudness)
        #expect(failures.map(\.trackID) == [broken, silent] && failures.map(\.message) == ["unreadable", nil])
    }

    @Test func segmentsOfOneFileAreAnalysedApart() async throws {
        let f = try Fixture()
        let one = try await f.track("1", asset: "cue", segment: 0)
        _ = try await f.track("2", asset: "cue", segment: 1)
        try await locate(f, asset: "cue")
        let targets = try waiting(f, 1)
        #expect(Set(targets.map(\.segmentKey)) == ["0+0@0", "1000+0@0"])
        try f.store.recordAnalysis(try #require(try f.store.analysisTarget(trackID: one)), kind: "loudness", algorithmVersion: 1, values: Data())
        #expect(try waiting(f, 1).map(\.segmentKey) == ["1000+0@0"])
    }

    @Test func alignmentFollowsTheVideoTheTrackShows() async throws {
        let f = try Fixture()
        let id = try await f.track("T", artist: "A", album: "Al", asset: "a")
        try await locate(f, asset: "a")
        try await f.store.pool.write { db in try db.execute(sql: "UPDATE track SET duration_ms = 200000") }
        let album: String = try f.column("SELECT album_id FROM track WHERE id = ?", [id])!
        func video(_ name: String, _ ms: Int64) throws -> String {
            let url = f.root.appendingPathComponent("\(name).mov")
            try Data(name.utf8).write(to: url)
            return try f.store.storeMotionFile(at: url, durationMs: ms)
        }
        func waiting(_ version: Int) throws -> [String] { try f.store.alignmentBacklog(currentVersion: version, limit: 10).items.map(\.motionHash) }
        let loop = try video("loop", 12_000), albumVideo = try video("album", 205_000), ownVideo = try video("own", 190_000)

        // A short loop has nothing to align with.
        try await f.store.setMotionArtwork(.album(album), variant: "square", hash: loop, source: .network(provider: "appleWeb", at: 1))
        #expect(try waiting(1).isEmpty)
        try await f.store.setMotionArtwork(.album(album), variant: "square", hash: albumVideo, source: .network(provider: "appleWeb", at: 1))
        #expect(try waiting(1) == [albumVideo])
        let target = try #require(try f.store.analysisTarget(trackID: id))
        try f.store.recordAlignment(target, motionHash: albumVideo, algorithmVersion: 1, offsetMs: 120, matched: true, confidence: 0.9)
        #expect(try waiting(1).isEmpty)
        #expect(try f.store.alignment(trackID: id, motionHash: albumVideo, currentVersion: 1).record?.offsetMs == 120)

        // The track gets its own video: only that one needs aligning.
        try await f.store.setMotionArtwork(.track(id), variant: "square", hash: ownVideo, source: .userFile(path: nil, at: 2))
        #expect(try waiting(1) == [ownVideo])
        #expect(try waiting(2) == [ownVideo])
    }
}
