//
//  LibraryWriteRevision.swift
//  kmgccc_player
//
//  The revision a client names when it writes, and the error it gets back.
//

import MuciLibraryStore
import PlayerAutomationProtocol

/// The opaque revision clients hand back. v2 counts changes, so a token is
/// the number of the change that last touched the thing it names.
public nonisolated enum AutomationRevision {
    public static func token(_ seq: Int64) -> String { "v2-\(seq)" }

    static func seq(_ token: String) -> Int64? {
        token.hasPrefix("v2-") ? Int64(token.dropFirst(3)) : nil
    }

    /// The guard a write needs so nothing overtakes it: the revision the
    /// client named, else the one just read.
    static func expectation(_ kind: LibraryRevision.Kind, _ id: String, _ token: String?, read seq: Int64) throws -> LibraryRevision {
        guard let token else { return LibraryRevision(kind, id, seq) }
        guard token == self.token(seq) else { throw AutomationFailure.conflict(expected: token, actual: self.token(seq)) }
        return LibraryRevision(kind, id, seq)
    }
}

/// An answer that is an error, thrown from wherever it is found.
public nonisolated struct AutomationFailure: Error {
    public var error: AutomationError

    public init(_ code: AutomationErrorCode, _ message: String, retryable: Bool = false, details: AutomationJSONValue? = nil) {
        error = AutomationError(code: code, message: message, retryable: retryable, details: details)
    }

    public static var interactionCancelled: Self {
        Self(.interactionRequired, "The App interaction was cancelled or is not available; no mutation was applied.")
    }

    public static func confirmationRequired(_ message: String = "此操作需要 dryRun=false，并提供 confirm=true。", details: AutomationJSONValue? = nil) -> Self {
        Self(.authorizationRequired, message, details: details ?? .object([
            "required": .array([.string("dryRun=false"), .string("confirm=true")])
        ]))
    }

    public static func conflict(expected: String, actual: String, message: String = "The item changed since it was queried.") -> Self {
        Self(.conflict, message, retryable: true, details: .object([
            "expectedRevision": .string(expected), "actualRevision": .string(actual)
        ]))
    }

    public static func sourceNotAuthorized(path: String) -> Self {
        Self(.permissionDenied, "The selected Source could not be authorized; no import Job was started.", details: .object([
            "path": .string(path), "reason": .string("securityScopedAccess")
        ]))
    }

    public static func selectionsUnavailable(_ error: any Error) -> Self {
        Self(.internalError, "The saved selection state could not be read or written.", retryable: true, details: .object(["reason": .string(String(describing: error))]))
    }

    public static var jobNotAccepted: Self {
        Self(.conflict, "The active library is changing; retry after the operation completes.", retryable: true)
    }
}
