import Foundation

/// Window-local drags carry identities, never audio URLs or copied media.
/// The session identity prevents a drop from writing into a different library.
public nonisolated struct LibraryTrackDragPayload: Equatable, Sendable {
    public let sessionID: UUID
    let sourceSelectionIdentity: String?
    public let trackIDs: [UUID]

    public init(sessionID: UUID, sourceSelectionIdentity: String? = nil, trackIDs: [UUID]) {
        self.sessionID = sessionID
        self.sourceSelectionIdentity = sourceSelectionIdentity
        var seen: Set<UUID> = []
        self.trackIDs = trackIDs.filter { seen.insert($0).inserted }
    }

    public static func draggedIDs(startingAt id: UUID, selectedIDs: Set<UUID>, orderedIDs: [UUID]) -> [UUID] {
        selectedIDs.contains(id) ? orderedIDs.filter { selectedIDs.contains($0) } : [id]
    }
}

/// Playlists, artists and albums are named by their library IDs.
public nonisolated enum LibraryTrackDropTarget: Equatable, Sendable {
    case playlist(String)
    case artist(String)
    case album(String)
    case playNow
}
