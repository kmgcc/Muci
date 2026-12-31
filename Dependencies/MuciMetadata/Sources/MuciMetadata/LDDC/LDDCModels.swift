//
//  LDDCModels.swift
//  myPlayer2
//
//  kmgccc_player - LDDC Data Models
//  Models for LDDC lyrics search API responses.
//

import Foundation

// MARK: - API Models

/// Source platforms for lyrics search
public enum LDDCSource: String, CaseIterable, Identifiable, Codable, Sendable {
    case LRCLIB
    case QM
    case KG
    case NE
    case AMLLDB

    public var id: String { rawValue }

    public nonisolated var displayName: String {
        switch self {
        case .LRCLIB: return "LRCLIB"
        case .QM: return "QQ音乐"
        case .KG: return "酷狗"
        case .NE: return "网易云"
        case .AMLLDB: return "AMLL DB"
        }
    }
}

/// Lyrics mode - line-by-line or verbatim (word-by-word)
public enum LDDCMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case line
    case verbatim

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .line: return "逐行"
        case .verbatim: return "逐词"
        }
    }
}

/// A lyrics search result candidate from /search API
public struct LDDCCandidate: Identifiable, Codable, Equatable, Sendable {
    public nonisolated let source: String
    public nonisolated let songId: String
    public nonisolated let score: Double
    public nonisolated let title: String
    public nonisolated let artist: String?
    public nonisolated let album: String?
    public nonisolated let durationMs: Int?
    public nonisolated let extra: [String: String]?

    public nonisolated init(
        source: String,
        songId: String,
        score: Double,
        title: String,
        artist: String?,
        album: String?,
        durationMs: Int?,
        extra: [String: String]?
    ) {
        self.source = source
        self.songId = songId
        self.score = score
        self.title = title
        self.artist = artist
        self.album = album
        self.durationMs = durationMs
        self.extra = extra
    }

    public var id: String { "\(source)-\(songId)" }

    enum CodingKeys: String, CodingKey {
        case source
        case songId = "id"
        case score
        case title
        case artist
        case album
        case durationMs = "duration_ms"
        case extra
    }

    public var sourceEnum: LDDCSource? {
        LDDCSource(rawValue: source)
    }

    // MARK: - Score Normalization

    /// Get normalized score in 0-100 range for display.
    /// AMLLDB raw scores are 0-1, LDDC raw scores are already 0-100.
    public nonisolated func normalizedScore() -> Double {
        // AMLLDB scores are 0-1, multiply by 100
        if source == "AMLLDB" {
            return min(100.0, max(0.0, score * 100.0))
        }

        // LDDC scores are already 0-100, use directly
        return min(100.0, max(0.0, score))
    }
}

/// Response from /search API
struct LDDCSearchResponse: Codable, Sendable {
    let results: [LDDCCandidate]
    let errors: [String]?
}

public nonisolated enum LDDCSourceSearchStatus: Sendable, Equatable {
    case completed
    case failed
    case timedOut
    case skipped
}

/// Results returned by one LDDC provider.
///
/// Keeping provider outcomes separate prevents one slow or unavailable source
/// from erasing results returned by the other sources.
public struct LDDCSourceSearchResult: Sendable {
    public nonisolated let source: LDDCSource
    public nonisolated let results: [LDDCCandidate]
    public nonisolated let errors: [String]
    public nonisolated let status: LDDCSourceSearchStatus
}

/// Response from /fetch_by_id API
struct LDDCFetchResponse: Codable, Sendable {
    let lrc: String?
    let error: String?
}

/// Response from /fetch_by_id_separate API
struct LDDCFetchSeparateResponse: Codable, Sendable {
    let lrcOrig: String?
    let lrcTrans: String?
    let error: String?

    enum CodingKeys: String, CodingKey {
        case lrcOrig = "lrc_orig"
        case lrcTrans = "lrc_trans"
        case error
    }
}

// MARK: - Error Types

enum LDDCError: LocalizedError, Sendable {
    case serverNotRunning
    case healthCheckFailed
    case startupFailed(String)
    case portUnavailable
    case requestFailed(String)
    case sourceTemporarilyUnavailable(String)
    case noResults
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .serverNotRunning:
            return NSLocalizedString("error.lddc.not_running", comment: "")
        case .healthCheckFailed:
            return NSLocalizedString("error.lddc.health_failed", comment: "")
        case .startupFailed(let msg):
            return String(format: NSLocalizedString("error.lddc.startup_failed", comment: ""), msg)
        case .portUnavailable:
            return NSLocalizedString("error.lddc.port_failed", comment: "")
        case .requestFailed(let msg):
            return String(format: NSLocalizedString("error.lddc.request_failed", comment: ""), msg)
        case .sourceTemporarilyUnavailable(let msg):
            return msg
        case .noResults:
            return "未找到可用歌词"
        case .invalidResponse:
            return NSLocalizedString("error.lddc.invalid_resp", comment: "")
        }
    }
}
