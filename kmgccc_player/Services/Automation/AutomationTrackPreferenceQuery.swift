import Foundation
import MuciLibraryStore
import PlayerAutomationProtocol

nonisolated enum AutomationTrackPreferenceQuery {
    static let filterFields: Set<String> = [
        "likeState",
        "playCountMin",
        "playCountMax",
        "completePlayCountMin",
        "skipCountMin",
        "lastPlayedAfter",
        "lastPlayedBefore",
        "totalPlayedSecondsMin",
        "preferenceScoreMin"
    ]

    static let sortFields: Set<String> = [
        "likeState",
        "playCount",
        "completePlayCount",
        "skipCount",
        "lastPlayedAt",
        "totalPlayedSeconds",
        "preferenceScore"
    ]

    static func requiresHistoryRead(in filter: AutomationJSONValue) -> Bool {
        guard case .object(let values) = filter else { return false }
        if !filterFields.isDisjoint(with: values.keys) { return true }

        for key in ["all", "any"] {
            guard case .array(let children) = values[key] else { continue }
            if children.contains(where: requiresHistoryRead(in:)) { return true }
        }
        if let child = values["not"], requiresHistoryRead(in: child) { return true }
        return false
    }

    static func requiresHistoryRead(sort: [AutomationJSONValue]) -> Bool {
        sort.contains { value in
            guard case .object(let values) = value,
                  case .string(let field) = values["field"] else { return false }
            return sortFields.contains(field)
        }
    }

    static func summary(_ stats: TrackStats) -> AutomationTrackPreferenceSummary {
        func date(_ ms: Int64?) -> Date? { ms.map { Date(timeIntervalSince1970: Double($0) / 1000) } }
        return AutomationTrackPreferenceSummary(
            playCount: stats.playCount,
            completePlayCount: stats.completePlayCount,
            skipCount: stats.skipCount,
            quickSkipCount: stats.quickSkipCount,
            totalPlayedSeconds: Double(stats.totalPlayedMs) / 1000,
            lastPlayedAt: date(stats.lastPlayedAt),
            lastCompletedAt: date(stats.lastCompletedAt),
            lastSkippedAt: date(stats.lastSkippedAt),
            likeState: stats.like.rawValue,
            preferenceScore: stats.preferenceScore ?? 0,
            effectiveWeight: stats.effectiveWeight ?? 1
        )
    }
}
