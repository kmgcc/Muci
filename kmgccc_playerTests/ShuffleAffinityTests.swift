import Foundation
import XCTest
@testable import kmgccc_player
@testable import MuciModels
@testable import MuciPlayer

final class ShuffleAffinityTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let duration = 200.0

    func testWeightsMatchTheReplayedReference() {
        // Reference values come from the offline replay used to choose the constants.
        let weights = ShuffleAffinity.weights(
            for: [candidate(plays: 20, heard: 12), candidate(plays: 10, heard: 3), candidate(plays: 0, heard: 0)],
            now: now
        )
        for (weight, expected) in zip(weights, [2.47173, 0.494352, 1.648721]) {
            XCTAssertEqual(weight, expected, accuracy: 1e-5)
        }
    }

    func testAFrequentlyPlayedSongOutweighsANeverPlayedOneDespiteManySkips() {
        // 99 plays, half of them skipped: the pattern of a favourite in a
        // library where most plays are cut short.
        let library = (0..<20).map { _ in candidate(plays: 12, heard: 4) }
        let weights = ShuffleAffinity.weights(
            for: [candidate(plays: 99, heard: 45), candidate(plays: 0, heard: 0)] + library, now: now
        )
        XCTAssertGreaterThan(weights[0], weights[1] * 2)
        XCTAssertGreaterThan(weights[1], weights[2], "A new song still gets a head start over an average one")
    }

    func testASingleSkipBarelyMovesANewSong() {
        let library = (0..<20).map { _ in candidate(plays: 12, heard: 4) }
        let weights = ShuffleAffinity.weights(
            for: [candidate(plays: 0, heard: 0), candidate(plays: 1, heard: 0.02)] + library, now: now
        )
        XCTAssertGreaterThan(weights[1], weights[0] * 0.4)
    }

    func testManualStateMovesTheWeight() {
        let weights = ShuffleAffinity.weights(
            for: [
                candidate(plays: 10, heard: 4),
                candidate(plays: 10, heard: 4, like: .liked),
                candidate(plays: 10, heard: 4, like: .disliked),
            ],
            now: now
        )
        XCTAssertGreaterThan(weights[1], weights[0])
        XCTAssertLessThan(weights[2], weights[0] / 10)
        XCTAssertGreaterThan(weights[2], 0)
    }

    func testWeightsStayFiniteAndBoundedForDamagedStats() {
        let odd = [
            candidate(plays: -3, heard: 5),
            candidate(plays: 4, heard: 9_000),
            ShuffleAffinity.Candidate(stats: TrackPreferenceStats(playCount: 5, completePlayCount: 5), duration: 0),
        ]
        for weight in ShuffleAffinity.weights(for: odd, now: now) {
            XCTAssertTrue(weight.isFinite)
            XCTAssertGreaterThan(weight, 0)
            XCTAssertLessThanOrEqual(weight, exp(ShuffleAffinity.scoreLimit))
        }
    }

    func testRecentPlayRecovers() {
        let weights = ShuffleAffinity.weights(
            for: [
                candidate(plays: 10, heard: 6, lastPlayed: now),
                candidate(plays: 10, heard: 6, lastPlayed: now.addingTimeInterval(-86_400)),
            ],
            now: now
        )
        XCTAssertEqual(weights[0] / weights[1], 0.5, accuracy: 0.01)
    }

    func testSamplerReturnsDistinctIndicesInProportion() {
        var generator = SeededGenerator(state: 7)
        var first = [0, 0, 0]
        for _ in 0..<6_000 {
            let picked = WeightedRandomSampler.sample(weights: [6, 3, 1], count: 3, using: &generator)
            XCTAssertEqual(Set(picked), [0, 1, 2])
            first[picked[0]] += 1
        }
        XCTAssertEqual(Double(first[0]) / 6_000, 0.6, accuracy: 0.03)
        XCTAssertEqual(Double(first[2]) / 6_000, 0.1, accuracy: 0.03)
    }

    func testSamplerSkipsUnusableWeightsAndSurvivesFullRejection() {
        var generator = SeededGenerator(state: 3)
        XCTAssertEqual(
            WeightedRandomSampler.sample(weights: [0, .nan, 2, -1], count: 4, using: &generator), [2]
        )
        XCTAssertEqual(
            WeightedRandomSampler.sample(weights: [1, 1], count: 2, using: &generator) { _, _ in 0 }.count, 2
        )
    }

    func testSpacingSeesNeighboursWithinTheSameBatch() {
        let first = ShuffleAffinity.SpacingKey(id: UUID(), artist: "A", album: "X")
        let sameAlbum = ShuffleAffinity.SpacingKey(id: UUID(), artist: "A", album: "X")
        let other = ShuffleAffinity.SpacingKey(id: UUID(), artist: "B", album: "Y")
        XCTAssertEqual(ShuffleAffinity.spacingFactor(for: sameAlbum, after: [first]), 0.56, accuracy: 1e-9)
        XCTAssertEqual(ShuffleAffinity.spacingFactor(for: other, after: [first]), 1)
        XCTAssertEqual(ShuffleAffinity.spacingFactor(for: sameAlbum, after: [first, other, other]), 1)
    }

    private func candidate(
        plays: Int, heard: Double, like: ManualLikeState = .none, lastPlayed: Date? = nil
    ) -> ShuffleAffinity.Candidate {
        .init(
            stats: TrackPreferenceStats(
                playCount: plays,
                totalPlayedSeconds: heard * duration,
                lastPlayedAt: lastPlayed,
                manualLikeState: like
            ),
            duration: duration
        )
    }
}

private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}
