//
//  LibraryTransitionStates.swift
//  kmgccc_player
//
//  What the windows still owe while the open library changes.
//

nonisolated struct FullscreenDeferredReleaseState: Equatable, Sendable {
    enum Action: Equatable, Sendable {
        case waitForTransition
        case requestWindowClose
        case complete
    }

    private(set) var didRequestClose = false

    mutating func nextAction(isTransitioning: Bool, hasWindow: Bool) -> Action {
        if isTransitioning { return .waitForTransition }
        guard hasWindow else { return .complete }
        guard !didRequestClose else { return .waitForTransition }
        didRequestClose = true
        return .requestWindowClose
    }
}

nonisolated struct LibraryHostRebuildState: Equatable, Sendable {
    private(set) var releaseGeneration: UInt64 = 0
    private(set) var pendingGeneration: UInt64?

    mutating func recordRelease() -> UInt64 {
        releaseGeneration &+= 1
        pendingGeneration = releaseGeneration
        return releaseGeneration
    }

    mutating func consumeRebuildAfterPublish() -> UInt64? {
        defer { pendingGeneration = nil }
        return pendingGeneration
    }
}
