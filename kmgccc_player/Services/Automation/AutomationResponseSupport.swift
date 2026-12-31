import Foundation
import MuciLibraryStore
import MuciPlayer
import PlayerAutomationProtocol

nonisolated enum AutomationResponseSupport {

    static func responseForRequest(
        _ response: AutomationResponse,
        requestID: UUID
    ) -> AutomationResponse {
        AutomationResponse(
            requestID: requestID,
            result: response.result,
            error: response.error,
            serverTime: response.serverTime,
            protocolVersion: response.protocolVersion
        )
    }

    static func interactionCancelled(for request: AutomationRequest) -> AutomationResponse {
        .failure(
            for: request,
            error: AutomationError(
                code: .interactionRequired,
                message: "The App interaction was cancelled or is not available; no mutation was applied.",
                retryable: false
            )
        )
    }

    static func confirmationRequired(
        for request: AutomationRequest,
        message: String = "此操作需要 dryRun=false，并提供 confirm=true。",
        details: AutomationJSONValue? = nil
    ) -> AutomationResponse {
        .failure(
            for: request,
            error: AutomationError(
                code: .authorizationRequired,
                message: message,
                details: details ?? .object([
                    "required": .array([.string("dryRun=false"), .string("confirm=true")])
                ])
            )
        )
    }

    static func requestDeadlineExpired(for request: AutomationRequest) -> AutomationResponse {
        .failure(
            for: request,
            error: AutomationError(
                code: .serverUnavailable,
                message: "The request deadline expired before the Job was accepted.",
                retryable: true,
                details: .object(["deadlineReached": .boolean(true)])
            )
        )
    }

    /// What a thrown error means to a client: its own mistake, something
    /// that changed meanwhile, or a failure of the App.
    static func failure(for request: AutomationRequest, error: any Error) -> AutomationResponse {
        .failure(for: request, error: automationError(error, method: request.method))
    }

    static func invalidParameters(for request: AutomationRequest, error: (any Error)? = nil) -> AutomationResponse {
        guard let error else {
            return .failure(for: request, error: AutomationError(code: .invalidRequest, message: "The request parameters are invalid."))
        }
        return failure(for: request, error: error)
    }

    private static func automationError(_ error: any Error, method: String) -> AutomationError {
        switch error {
        case let failure as AutomationFailure:
            return failure.error
        case AutomationParameterError.unknown(let keys):
            let accepted = AutomationToolCatalog.acceptedParameters(for: method)
            return AutomationError(
                code: .invalidRequest,
                message: error.localizedDescription + (accepted.isEmpty ? "" : " Accepted: " + accepted.joined(separator: ", ") + "."),
                details: .object(["unknownParameters": .array(keys.map { .string($0) })]))
        case is AutomationParameterError, is AutomationFileOperationError:
            return AutomationError(code: .invalidRequest, message: error.localizedDescription)
        case is LibraryOperationError, StoreLibrarySessionError.closed:
            return AutomationFailure.jobNotAccepted.error
        case let error as LibraryManagerError:
            return libraryError(error)
        case CommandError.changed(let expected, let actual):
            return AutomationFailure.conflict(expected: AutomationRevision.token(expected.revision), actual: AutomationRevision.token(actual)).error
        case CommandError.notFound(let id):
            return AutomationError(code: .invalidRequest, message: "The requested item was not found.", details: .object(["id": .string(id)]))
        case CommandError.invalid(let reason):
            return AutomationError(code: .invalidRequest, message: "The change is not valid.", details: .object(["reason": .string(reason)]))
        default:
            return AutomationError(code: .internalError, message: "The automation operation failed.",
                                   details: .object(["reason": .string(String(describing: error))]))
        }
    }

    private static func libraryError(_ error: LibraryManagerError) -> AutomationError {
        let message = error.errorDescription ?? "The library lifecycle operation failed."
        func result(_ code: AutomationErrorCode, retryable: Bool = false, _ extra: [String: AutomationJSONValue] = [:]) -> AutomationError {
            AutomationError(code: code, message: message, retryable: retryable,
                            details: .object(["reason": .string(String(describing: error))].merging(extra) { $1 }))
        }
        switch error {
        case .missing: return result(.interactionRequired, ["nextAction": .string(AutomationMethod.libraryOpen)])
        case .inUse: return result(.conflict, retryable: true)
        case .occupied(let path): return result(.conflict, ["path": .string(path)])
        case .copy(let url, let original): return result(.conflict, ["path": .string(url.path), "originalPath": .string(original.path)])
        case .needsMigration(let url): return result(.interactionRequired, ["path": .string(url.path), "nextAction": .string(AutomationMethod.libraryMigrationStart)])
        case .damaged(let url): return result(.interactionRequired, ["path": .string(url.path), "nextAction": .string(AutomationMethod.storageRestore)])
        case .holdsMusic: return result(.conflict)
        case .noLibrary, .unreadable, .newerFormat, .noSpaceToUpgrade, .notRegistered, .otherLibrary, .emptyName, .network, .cloudSync:
            return result(.invalidRequest)
        case .registryUnreadable, .registryNotSaved, .notCreated, .notMoved, .notRecycled: return result(.internalError, retryable: true)
        }
    }

    static func encodeResult<Value: Encodable>(
        _ value: Value,
        for request: AutomationRequest
    ) -> AutomationResponse {
        do {
            let data = try AutomationWireCoding.encoder().encode(value)
            let json = try AutomationWireCoding.decoder().decode(
                AutomationJSONValue.self,
                from: data
            )
            return .success(for: request, result: json)
        } catch {
            return .failure(
                for: request,
                error: AutomationError(
                    code: .internalError,
                    message: "Failed to encode automation response.",
                    details: .object(["reason": .string(String(describing: error))])
                )
            )
        }
    }

    static func jsonValue<Value: Encodable>(for value: Value) -> AutomationJSONValue? {
        guard let data = try? AutomationWireCoding.encoder().encode(value) else { return nil }
        return try? AutomationWireCoding.decoder().decode(AutomationJSONValue.self, from: data)
    }

    static func isObject(_ value: AutomationJSONValue?) -> Bool {
        guard let value else { return false }
        if case .object = value { return true }
        return false
    }

    /// CLI requests commonly omit params while MCP tools/call conventionally
    /// supplies an empty arguments object. Both represent a no-argument call.
    static func isEmptyParameters(_ value: AutomationJSONValue?) -> Bool {
        guard let value else { return true }
        switch value {
        case .null:
            return true
        case .object(let values):
            return values.isEmpty
        default:
            return false
        }
    }

    static func unsupportedMethod(for request: AutomationRequest) -> AutomationResponse {
        let suggestions = AutomationToolCatalog.suggestions(for: request.method)
        let hint = suggestions.isEmpty
            ? ""
            : " Did you mean " + suggestions.joined(separator: ", ") + "?"
        return .failure(
            for: request,
            error: AutomationError(
                code: .methodNotFound,
                message: "Unsupported automation method: \(request.method)." + hint
            )
        )
    }
}
