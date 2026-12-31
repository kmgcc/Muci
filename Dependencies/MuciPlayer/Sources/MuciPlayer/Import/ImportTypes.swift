//
//  ImportTypes.swift
//  kmgccc_player
//
//  Where an import came from, what it may look up, and what went wrong.
//

import Foundation

public nonisolated enum LibraryImportOrigin: String, Sendable, Equatable {
    case toolbar
    case menu
    case windowDrop
    case playlistDrop
    case setup
    case sourceMonitor
    case automation
}

/// Controls whether an automation import may make online enrichment requests.
/// Migration imports keep embedded file data and leave restored metadata as the
/// final write for each imported track.
public nonisolated enum LibraryImportEnrichmentPolicy: String, Sendable, Equatable {
    case standard
    case migration
}

public nonisolated struct ImportInputFailure: Sendable, Equatable {
    public let url: URL
    public let message: String
}

/// A compact, user-visible record of one import attempt.  The import dialog is
/// transient, so the report lives in UI state until the user dismisses it and
/// can still inspect a source-monitor failure after the background scan ends.
public nonisolated struct LibraryImportFailureReport: Identifiable, Sendable, Equatable {
    public let id: UUID
    let origin: LibraryImportOrigin
    let createdAt: Date
    public let failures: [ImportInputFailure]

    init(
        id: UUID = UUID(),
        origin: LibraryImportOrigin,
        failures: [ImportInputFailure],
        createdAt: Date = Date()
    ) {
        self.id = id
        self.origin = origin
        self.createdAt = createdAt
        var seenFailures = Set<String>()
        self.failures = failures.filter { failure in
            let key = "\(LibraryImportSourceEntry.canonicalPath(failure.url))|\(failure.message)"
            return seenFailures.insert(key).inserted
        }
    }
}

actor ImportCancellationToken {
    private var cancelled = false
    private var cancellationHandlers: [UUID: @Sendable () -> Void] = [:]

    func requestCancel() {
        cancelled = true
        let handlers = cancellationHandlers.values
        cancellationHandlers.removeAll()
        for handler in handlers { handler() }
    }

    func registerCancellationHandler(_ handler: @escaping @Sendable () -> Void) throws -> UUID {
        try checkCancellation()
        let id = UUID()
        cancellationHandlers[id] = handler
        return id
    }

    func removeCancellationHandler(_ id: UUID) {
        cancellationHandlers.removeValue(forKey: id)
    }

    var isCancelled: Bool {
        cancelled
    }

    func checkCancellation() throws {
        if cancelled || Task.isCancelled {
            throw CancellationError()
        }
    }
}
