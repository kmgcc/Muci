import Foundation

public nonisolated enum TrackAvailability: String, CaseIterable, Codable, Sendable {
    case available
    case checking
    case stale
    case missing
    case permissionDenied
    case volumeUnavailable
    case notDownloaded

    public var isPlayable: Bool { self == .available || self == .stale }
    public var isRecoverable: Bool {
        switch self {
        case .checking, .stale, .permissionDenied, .volumeUnavailable, .notDownloaded:
            return true
        case .available, .missing:
            return false
        }
    }
}
