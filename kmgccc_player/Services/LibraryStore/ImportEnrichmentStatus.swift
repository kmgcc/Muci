//
//  ImportEnrichmentStatus.swift
//  kmgccc_player
//
//  What the sidebar and the status dialog show about looking up imported songs.
//

import Foundation

/// Row-level status for the click-through enrichment status dialog.
nonisolated enum ImportEnrichmentRowStatus: String, Sendable {
    case waiting
    case running
    case flushPending
    case completed
    case failed

    var title: String {
        switch self {
        case .waiting: return "等待中"
        case .running: return "补全中"
        case .flushPending: return "待提交"
        case .completed: return "已完成"
        case .failed: return "失败"
        }
    }
}

/// Per-track snapshot consumed by the enrichment status dialog. Published
/// alongside `progress` so the dialog can observe live updates.
nonisolated struct ImportEnrichmentRowSnapshot: Identifiable, Sendable, Equatable {
    let id: UUID
    let title: String
    let artist: String
    let status: ImportEnrichmentRowStatus
    /// Parts currently being fetched, e.g. ["歌词", "封面"].
    let activePartLabels: [String]
    /// Labels of parts that failed or found no results, e.g. ["歌词", "封面"].
    let failedPartLabels: [String]
}

/// Terminal summary of a finished enrichment session. Drives the
/// persistent green sidebar notice shown after all background enrichment
/// completes; cleared when a new session starts or the user dismisses it.
nonisolated struct ImportEnrichmentCompletionSummary: Sendable, Equatable {
    let totalCount: Int
    let failedCount: Int
    let failedTrackIDs: [UUID]
}
