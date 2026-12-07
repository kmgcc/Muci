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

    @Test func analysisGoesStaleOnNewInputOrAlgorithm() async throws {
        let f = try Fixture()
        let id = try await f.track("T", asset: "a")
        try await locate(f, asset: "a")
        #expect(try f.store.analysis(trackID: id, kind: "loudness", currentVersion: 3) == .missing)
        #expect(try f.store.staleAnalyses(kind: "loudness", currentVersion: 3).map(\.assetID) == ["a"])

        let target = try #require(try f.store.analysisTarget(trackID: id))
        #expect(try f.store.recordAnalysis(target, kind: "loudness", algorithmVersion: 3, values: Data([1])))
        #expect(try f.store.analysis(trackID: id, kind: "loudness", currentVersion: 3).record?.values == Data([1]))
        #expect(try f.store.staleAnalyses(kind: "loudness", currentVersion: 3).isEmpty)
        if case .stale(_, .algorithm) = try f.store.analysis(trackID: id, kind: "loudness", currentVersion: 4) {} else { Issue.record("not stale") }

        // The file changed: the old value stays readable but is stale.
        try await f.store.pool.write { db in try db.execute(sql: "UPDATE media_location SET mtime_ns = 8 WHERE media_asset_id = 'a'") }
        let state = try f.store.analysis(trackID: id, kind: "loudness", currentVersion: 3)
        #expect(state == .stale(AnalysisRecord(kind: "loudness", algorithmVersion: 3, values: Data([1]), analyzedAt: state.record?.analyzedAt), .input))
        // A result computed from the old file is refused.
        #expect(try !f.store.recordAnalysis(target, kind: "loudness", algorithmVersion: 3, values: Data([2])))
        #expect(try f.store.queueAnalysisJobs(kind: "analysis.loudness", targets: f.store.staleAnalyses(kind: "loudness", currentVersion: 3)) == 1)
        #expect(try f.store.queueAnalysisJobs(kind: "analysis.loudness", targets: f.store.staleAnalyses(kind: "loudness", currentVersion: 3)) == 0)
    }

    @Test func segmentsOfOneFileAreAnalysedApart() async throws {
        let f = try Fixture()
        let one = try await f.track("1", asset: "cue", segment: 0)
        _ = try await f.track("2", asset: "cue", segment: 1)
        try await locate(f, asset: "cue")
        let targets = try f.store.staleAnalyses(kind: "loudness", currentVersion: 1)
        #expect(Set(targets.map(\.segmentKey)) == ["0+0@0", "1000+0@0"])
        try f.store.recordAnalysis(try #require(try f.store.analysisTarget(trackID: one)), kind: "loudness", algorithmVersion: 1, values: Data())
        #expect(try f.store.staleAnalyses(kind: "loudness", currentVersion: 1).map(\.segmentKey) == ["1000+0@0"])
    }

    @Test func alignmentFollowsTheVideoTheTrackShows() async throws {
        let f = try Fixture()
        let id = try await f.track("T", artist: "A", album: "Al", asset: "a")
        try await locate(f, asset: "a")
        let album: String = try f.column("SELECT album_id FROM track WHERE id = ?", [id])!
        let first = f.root.appendingPathComponent("1.mov"), second = f.root.appendingPathComponent("2.mov")
        try Data("one".utf8).write(to: first); try Data("two".utf8).write(to: second)
        let albumVideo = try f.store.storeMotionFile(at: first)
        let ownVideo = try f.store.storeMotionFile(at: second)

        try await f.store.setMotionArtwork(.album(album), variant: "square", hash: albumVideo, source: .network(provider: "appleWeb", at: 1))
        #expect(try f.store.staleAlignments(currentVersion: 1).map(\.motionHash) == [albumVideo])
        let target = try #require(try f.store.analysisTarget(trackID: id))
        try f.store.recordAlignment(target, motionHash: albumVideo, algorithmVersion: 1, offsetMs: 120, matched: true, confidence: 0.9)
        #expect(try f.store.staleAlignments(currentVersion: 1).isEmpty)
        #expect(try f.store.alignment(trackID: id, motionHash: albumVideo, currentVersion: 1).record?.offsetMs == 120)

        // The track gets its own video: only that one needs aligning.
        try await f.store.setMotionArtwork(.track(id), variant: "square", hash: ownVideo, source: .userFile(path: nil, at: 2))
        #expect(try f.store.staleAlignments(currentVersion: 1).map(\.motionHash) == [ownVideo])
        #expect(try f.store.staleAlignments(currentVersion: 2).count == 1)
    }
}
