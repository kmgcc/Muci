import Foundation
import MuciLibraryStore
import PlayerAutomationProtocol
@testable import kmgccc_player
import XCTest

final class AutomationTrackPreferenceQueryTests: XCTestCase {
    func testHistoryScopeRequirementFindsNestedPredicatesAndSorts() {
        let filter: AutomationJSONValue = .object([
            "all": .array([
                .object(["titleContains": .string("live")]),
                .object(["not": .object(["likeState": .string("disliked")])])
            ])
        ])
        XCTAssertTrue(AutomationTrackPreferenceQuery.requiresHistoryRead(in: filter))
        XCTAssertFalse(AutomationTrackPreferenceQuery.requiresHistoryRead(in: .object([
            "all": .array([.object(["titleContains": .string("live")])])
        ])))
        XCTAssertTrue(AutomationTrackPreferenceQuery.requiresHistoryRead(sort: [
            .object(["field": .string("lastPlayedAt"), "direction": .string("desc")])
        ]))
        XCTAssertFalse(AutomationTrackPreferenceQuery.requiresHistoryRead(sort: [
            .object(["field": .string("title"), "direction": .string("asc")])
        ]))
    }

    func testSummaryRoundTrip() throws {
        var stats = TrackStats()
        stats.playCount = 7
        stats.totalPlayedMs = 2_880_000
        stats.lastPlayedAt = 1_750_000_000_000
        stats.like = .liked
        stats.preferenceScore = 0.7
        let encoded = try AutomationWireCoding.encoder().encode(AutomationTrackPreferenceQuery.summary(stats, shuffleWeight: 1.5))
        let decoded = try AutomationWireCoding.decoder().decode(AutomationTrackPreferenceSummary.self, from: encoded)
        XCTAssertEqual(decoded.playCount, 7)
        XCTAssertEqual(decoded.totalPlayedSeconds, 2_880)
        XCTAssertEqual(decoded.lastPlayedAt, Date(timeIntervalSince1970: 1_750_000_000))
        XCTAssertEqual(decoded.likeState, "liked")
        XCTAssertEqual(decoded.preferenceScore, 0.7)
        XCTAssertEqual(decoded.effectiveWeight, 1.5)
    }
}
