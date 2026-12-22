import Foundation
import MuciLibraryStore
import PlayerAutomationProtocol

/// The open library behind a request, and the one way its handlers answer.
@MainActor
struct AutomationSessionAccess {
    private weak var appSession: AppSessionHost?

    init(appSession: AppSessionHost?) {
        self.appSession = appSession
    }

    func activeSession(for request: AutomationRequest) -> StoreLibrarySession? {
        guard let session = appSession?.storeSession, session.isOpen else { return nil }
        guard request.context.libraryID == nil || request.context.libraryID == session.context.id else { return nil }
        return session
    }

    /// The library last found damaged, if the request means that one.
    func damagedLibrary(for request: AutomationRequest) -> LibraryManager.DamagedLibrary? {
        guard let damaged = appSession?.libraries.damaged, request.context.libraryID == nil || request.context.libraryID == damaged.id else { return nil }
        return damaged
    }

    func noActiveLibraryResponse(for request: AutomationRequest) -> AutomationResponse {
        .failure(
            for: request,
            error: AutomationError(
                code: appSession == nil ? .serverUnavailable : .libraryNotActive,
                message: appSession == nil
                    ? "The player App is no longer available."
                    : "The requested library is not active.",
                retryable: true
            )
        )
    }

    /// Runs a request that needs the App but no open library.
    func respondWithoutLibrary(
        _ request: AutomationRequest,
        _ body: @MainActor (AppSessionHost, AutomationParameters) async throws -> any Encodable & Sendable
    ) async -> AutomationResponse {
        guard let appSession else { return noActiveLibraryResponse(for: request) }
        do {
            return AutomationResponseSupport.encodeResult(try await body(appSession, try AutomationParameters(request)), for: request)
        } catch {
            return AutomationResponseSupport.failure(for: request, error: error)
        }
    }

    /// Runs a request on the open library. Whatever the body throws becomes
    /// the answer; its value is encoded off the main thread.
    func respond(
        _ request: AutomationRequest,
        grantedScopes: @escaping @MainActor () -> Set<AutomationScope> = { [] },
        _ body: @MainActor (AutomationCall) async throws -> any Encodable & Sendable
    ) async -> AutomationResponse {
        guard let appSession, let session = activeSession(for: request) else { return noActiveLibraryResponse(for: request) }
        do {
            let call = AutomationCall(request: request, appSession: appSession, session: session,
                                      parameters: try AutomationParameters(request), grantedScopes: grantedScopes)
            let value = try await body(call)
            return await Task.detached(priority: .userInitiated) { AutomationResponseSupport.encodeResult(value, for: request) }.value
        } catch {
            return AutomationResponseSupport.failure(for: request, error: error)
        }
    }
}

/// One request on the open library.
@MainActor
struct AutomationCall {
    let request: AutomationRequest
    let appSession: AppSessionHost
    let session: StoreLibrarySession
    let parameters: AutomationParameters
    let grantedScopes: @MainActor () -> Set<AutomationScope>

    var libraryID: UUID { session.context.id }

    var playback: StorePlaybackStack {
        get throws {
            guard let playback = session.playback else { throw StoreLibrarySessionError.closed }
            return playback
        }
    }

    func dryRun(default value: Bool = false) throws -> Bool { try parameters.boolean("dryRun", default: value) }

    func requireScope(_ scope: AutomationScope, message: String, details: AutomationJSONValue? = nil) throws {
        guard grantedScopes().contains(scope) else {
            throw AutomationFailure(.permissionDenied, message, details: details ?? .object(["requiredScope": .string(scope.rawValue)]))
        }
    }

    /// `confirm=true` from the client, then the listener's own consent.
    func confirmed(details: AutomationJSONValue? = nil, title: String, text: String) async throws {
        guard try parameters.boolean("confirm", default: false) else { throw AutomationFailure.confirmationRequired(details: details) }
        guard await AutomationInteraction.confirmDestructiveOperation(title: title, message: text) else { throw AutomationFailure.interactionCancelled }
        guard session.isOpen, appSession.storeSession === session else { throw StoreLibrarySessionError.closed }
    }

    /// The asked revision must be the one now shown.
    func expect(_ expected: String?, is actual: String, message: String = "The item changed since it was queried.") throws {
        if let expected, expected != actual { throw AutomationFailure.conflict(expected: expected, actual: actual, message: message) }
    }

    func records(_ ids: [UUID]) async throws -> [TrackRecord] {
        guard !ids.isEmpty else { return [] }
        let keys = ids.map(\.uuidString)
        let records = try await session.read { try $0.trackRecords(keys).value }
        guard records.count == Set(keys).count else { throw AutomationParameterError.invalidValue("trackIDs") }
        return records
    }

    func record(_ id: UUID) async throws -> TrackRecord {
        guard let record = try await session.read({ try $0.trackRecords([id.uuidString]).value.first }) else {
            throw AutomationParameterError.missingResource("trackID")
        }
        return record
    }

    func playlist(_ id: UUID) async throws -> PlaylistRecord {
        guard let playlist = try await session.read({ try $0.playlistRecords([id.uuidString]).value.first }) else {
            throw AutomationFailure(.invalidRequest, "Playlist not found: \(id.uuidString)", details: .object(["playlistID": .string(id.uuidString)]))
        }
        return playlist
    }
}

extension AutomationCall {
    /// `filePaths`, each once.
    func importFiles() throws -> [URL] {
        guard case .array(let values)? = parameters.values["filePaths"], (1...5_000).contains(values.count) else {
            throw AutomationParameterError.outOfRange("filePaths")
        }
        var seen: Set<String> = []
        return try values.compactMap { value in
            guard case .string(let raw) = value else { throw AutomationParameterError.invalidType("filePaths", expected: "array of absolute paths") }
            let path = (raw as NSString).expandingTildeInPath
            guard path.hasPrefix("/") else { throw AutomationParameterError.invalidValue("filePaths") }
            let url = URL(fileURLWithPath: path).standardizedFileURL
            return seen.insert(url.resolvingSymlinksInPath().path).inserted ? url : nil
        }
    }

    /// The files as the App can read them. Those it cannot are asked for in
    /// the picker a window import uses; missing ones are left to the import
    /// to report.
    func readable(_ urls: [URL]) async throws -> [URL] {
        func locked(_ urls: [URL]) async throws -> [URL] {
            try await offMain { urls.filter { FileManager.default.fileExists(atPath: $0.path) && !FileManager.default.isReadableFile(atPath: $0.path) } }
        }
        let inaccessible = try await locked(urls)
        guard !inaccessible.isEmpty else { return urls }
        guard let picked = await StoreImportService.pickFiles() else { throw AutomationFailure.interactionCancelled }
        let byPath = Dictionary(picked.map { ($0.resolvingSymlinksInPath().path, $0) }) { first, _ in first }
        if let refused = inaccessible.first(where: { byPath[$0.resolvingSymlinksInPath().path] == nil }) { throw AutomationFailure.sourceNotAuthorized(path: refused.path) }
        let chosen = urls.map { byPath[$0.resolvingSymlinksInPath().path] ?? $0 }
        if let refused = try await locked(chosen).first { throw AutomationFailure.sourceNotAuthorized(path: refused.path) }
        return chosen
    }

    func selections(_ store: AutomationSelectionStore) throws -> [AutomationSelectionSnapshot] {
        do { return try store.load(libraryID: libraryID) } catch { throw AutomationFailure.selectionsUnavailable(error) }
    }

    /// The saved selection `selectionID` names.
    func selection(in snapshots: [AutomationSelectionSnapshot]) throws -> AutomationSelectionSnapshot {
        let id = try parameters.uuid("selectionID", required: true)!
        guard let one = snapshots.first(where: { $0.summary.id == id }) else {
            throw AutomationFailure(.invalidRequest, "The requested selection snapshot does not exist or has expired.", details: .object(["selectionID": .string(id.uuidString)]))
        }
        return one
    }
}

/// The opaque revision clients hand back. v2 counts changes, so a token is
/// the number of the change that last touched the thing it names.
nonisolated enum AutomationRevision {
    static func token(_ seq: Int64) -> String { "v2-\(seq)" }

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
nonisolated struct AutomationFailure: Error {
    var error: AutomationError

    init(_ code: AutomationErrorCode, _ message: String, retryable: Bool = false, details: AutomationJSONValue? = nil) {
        error = AutomationError(code: code, message: message, retryable: retryable, details: details)
    }

    static var interactionCancelled: Self {
        Self(.interactionRequired, "The App interaction was cancelled or is not available; no mutation was applied.")
    }

    static func confirmationRequired(_ message: String = "此操作需要 dryRun=false，并提供 confirm=true。", details: AutomationJSONValue? = nil) -> Self {
        Self(.authorizationRequired, message, details: details ?? .object([
            "required": .array([.string("dryRun=false"), .string("confirm=true")])
        ]))
    }

    static func conflict(expected: String, actual: String, message: String = "The item changed since it was queried.") -> Self {
        Self(.conflict, message, retryable: true, details: .object([
            "expectedRevision": .string(expected), "actualRevision": .string(actual)
        ]))
    }

    static func sourceNotAuthorized(path: String) -> Self {
        Self(.permissionDenied, "The selected Source could not be authorized; no import Job was started.", details: .object([
            "path": .string(path), "reason": .string("securityScopedAccess")
        ]))
    }

    static func selectionsUnavailable(_ error: any Error) -> Self {
        Self(.internalError, "The saved selection state could not be read or written.", retryable: true, details: .object(["reason": .string(String(describing: error))]))
    }

    static var jobNotAccepted: Self {
        Self(.conflict, "The active library is changing; retry after the operation completes.", retryable: true)
    }
}
