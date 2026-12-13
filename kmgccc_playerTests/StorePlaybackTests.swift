import AudioToolbox
import MuciLibraryStore
import XCTest
@testable import kmgccc_player

/// Phase 4a v2 playback: which queued songs a change batch touches, and the
/// loudness plan built from database inputs instead of v1's cache.
@MainActor
final class StorePlaybackTests: XCTestCase {
    func testQueueChangeKeepsOnlyQueuedSongsAndDeletionWins() {
        var batch = LibraryChangeBatch(seq: 7)
        batch.tracksDeleted = ["a", "z"]
        batch.tracksUpdated = ["b": [.display], "y": [.order]]
        batch.media = ["c"]
        batch.stats = ["a", "d"]
        batch.albums = ["album"]

        let change = StoreQueueChange(batch: batch, queued: ["a", "b", "c", "d", "e"])

        XCTAssertEqual(change.deleted, ["a"])
        XCTAssertEqual(change.reread, ["b", "c", "d"])
        XCTAssertFalse(change.isEmpty)
        XCTAssertTrue(StoreQueueChange(batch: batch, queued: ["e"]).isEmpty)
    }

    func testLoudnessPlanWaitsForTheWholeAlbumThenUsesAlbumGain() {
        let planner = StoreLoudnessPlanner()
        let first = Track(title: "One", artist: "Band", album: "Real Album")
        let second = Track(title: "Two", artist: "Band", album: "Real Album")
        let enabled = AudioLoudnessConfiguration(enabled: true)

        var loaded = StoreLoudnessPlanner.Loaded()
        for track in [first, second] {
            loaded.members[track.id] = LoudnessAlbumMember(
                trackID: track.id, album: "Real Album", albumArtist: "Band", artist: "Band",
                codec: "flac", sampleRateHz: 48_000)
            loaded.albumOfTrack[track.id] = "album-1"
        }
        loaded.albums["album-1"] = (type: nil, unified: nil, memberIDs: [first.id, second.id])
        loaded.records[first.id] = record(first.id, lufs: -10)
        planner.absorb(loaded)

        XCTAssertEqual(planner.plan(track: first, configuration: AudioLoudnessConfiguration()), .disabled)

        let waiting = planner.plan(track: first, configuration: enabled)
        XCTAssertEqual(waiting.albumKey, "album-1")
        XCTAssertTrue(waiting.awaitingAlbum)
        XCTAssertTrue(waiting.trackMeasured)
        XCTAssertEqual(waiting.decision.source, LoudnessGainDecision.Source.track)

        var more = StoreLoudnessPlanner.Loaded()
        more.records[second.id] = record(second.id, lufs: -16)
        planner.absorb(more)

        let unified = planner.plan(track: first, configuration: enabled)
        XCTAssertEqual(unified.albumKey, "album-1")
        XCTAssertFalse(unified.awaitingAlbum)
        XCTAssertEqual(unified.decision.source, LoudnessGainDecision.Source.album)
        XCTAssertEqual(planner.plan(track: second, configuration: enabled).decision, unified.decision)

        // A deleted member leaves a one-song album: back to track gain.
        planner.forget([second.id])
        let alone = planner.plan(track: first, configuration: enabled)
        XCTAssertNil(alone.albumKey)
        XCTAssertEqual(alone.decision.source, LoudnessGainDecision.Source.track)
    }

    func testAlbumSwitchOffReturnsToTrackGainAfterReread() {
        let planner = StoreLoudnessPlanner()
        let first = Track(title: "One", artist: "Band", album: "Real Album")
        let second = Track(title: "Two", artist: "Band", album: "Real Album")
        let enabled = AudioLoudnessConfiguration(enabled: true)
        var loaded = StoreLoudnessPlanner.Loaded()
        for track in [first, second] {
            loaded.members[track.id] = LoudnessAlbumMember(
                trackID: track.id, album: "Real Album", albumArtist: "Band", artist: "Band",
                codec: "flac", sampleRateHz: 48_000)
            loaded.albumOfTrack[track.id] = "album-1"
        }
        loaded.albums["album-1"] = (type: nil, unified: nil, memberIDs: [first.id, second.id])
        loaded.records[first.id] = record(first.id, lufs: -10)
        loaded.records[second.id] = record(second.id, lufs: -16)
        planner.absorb(loaded)
        XCTAssertEqual(planner.plan(track: first, configuration: enabled).decision.source, LoudnessGainDecision.Source.album)

        XCTAssertEqual(planner.knownTracks(inAlbums: ["album-1"]), [first.id.uuidString, second.id.uuidString])
        XCTAssertEqual(planner.knownTracks(inAlbums: ["other"]), [])

        var switched = StoreLoudnessPlanner.Loaded()
        switched.albums["album-1"] = (type: nil, unified: false, memberIDs: [first.id, second.id])
        planner.absorb(switched)
        let alone = planner.plan(track: first, configuration: enabled)
        XCTAssertNil(alone.albumKey)
        XCTAssertEqual(alone.decision.source, LoudnessGainDecision.Source.track)
    }

    func testLoudnessRecordForAnotherTrimSettingIsNotUsed() {
        let planner = StoreLoudnessPlanner()
        let track = Track(title: "One", artist: "Band", album: "Real Album")
        var stale = record(track.id, lufs: -10)
        stale.playbackAACGaplessTrimEnabled.toggle()
        var loaded = StoreLoudnessPlanner.Loaded()
        loaded.records[track.id] = stale
        planner.absorb(loaded)

        let plan = planner.plan(track: track, configuration: AudioLoudnessConfiguration(enabled: true))
        XCTAssertFalse(plan.trackMeasured)
        XCTAssertEqual(plan.decision.source, LoudnessGainDecision.Source.missing)
    }

    // MARK: - Fixtures

    private func record(_ id: UUID, lufs: Double) -> LoudnessTrackRecord {
        LoudnessTrackRecord(
            id: id,
            cacheRecordVersion: LoudnessTrackRecord.currentCacheRecordVersion,
            metadataParserVersion: LoudnessMetadata.currentParserVersion,
            playbackAACGaplessTrimEnabled: AppSettings.shared.audioAACGaplessTrimEnabled,
            fileIdentity: LoudnessFileIdentity(
                pathDigest: "digest", resourceIdentifier: nil, fileSize: 1, modificationTimeNanoseconds: 1),
            measurement: measurement(lufs: lufs),
            metadata: .empty,
            analyzedAt: Date(timeIntervalSince1970: 0)
        )
    }

    private func measurement(lufs: Double) -> LoudnessMeasurement {
        var histogram = LoudnessEnergyHistogram()
        let energy = Foundation.pow(10.0, (lufs + 0.691) / 10)
        for _ in 0..<10 { _ = histogram.add(linearEnergy: energy) }
        return LoudnessMeasurement(
            status: .available,
            format: DSPAudioFormat(
                sampleRate: 48_000, channelCount: 1, rawLayoutData: nil,
                channelLabels: [UInt32(kAudioChannelLabel_Mono)], layoutIsKnown: true),
            validStartFrame: 0,
            validEndFrame: 48_000,
            analyzerVersion: LoudnessMeasurement.currentAnalyzerVersion,
            decoderRuleVersion: LoudnessMeasurement.currentDecoderRuleVersion,
            trimPolicyVersion: LoudnessMeasurement.currentTrimPolicyVersion,
            analysisFrameRange: "provided-decoded-frames-v2",
            playbackAACGaplessTrimEnabled: AppSettings.shared.audioAACGaplessTrimEnabled,
            integratedLUFS: lufs,
            samplePeakDBFS: -3,
            truePeakDBTP: -3,
            gatedBlockEnergyHistogram: histogram,
            gatedBlockCount: histogram.blockCount,
            blockFrames: 19_200,
            blockStepFrames: 4_800,
            confidence: 0.6,
            diagnostics: []
        )
    }
}
