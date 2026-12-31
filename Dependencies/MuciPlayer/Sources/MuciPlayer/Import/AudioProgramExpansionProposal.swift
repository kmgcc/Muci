import Foundation

public nonisolated struct AudioProgramExpansionProposal: Identifiable, Sendable, Equatable {
    public let id: UUID
    let sourceURL: URL
    let oldTrackIDs: [UUID]
    let trackCount: Int
}
