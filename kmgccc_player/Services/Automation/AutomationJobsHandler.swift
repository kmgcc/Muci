import Foundation
import MuciLibraryStore
import MuciPlayer
import PlayerAutomationIPC
import PlayerAutomationProtocol

/// The long operations of the open library.
@MainActor
struct AutomationJobsHandler {
    private let sessionAccess: AutomationSessionAccess

    init(appSession: AppSessionHost?) {
        sessionAccess = AutomationSessionAccess(appSession: appSession)
    }

    func handle(_ request: AutomationRequest, cancellation: AutomationIPCCancellationToken?) async -> AutomationResponse {
        await sessionAccess.respond(request) { call in
            switch request.method {
            case AutomationMethod.jobsList: AutomationJobListResult(jobs: call.session.operations.knownTaskDescriptors.map(AutomationJobProjection.makeJobSummary))
            case AutomationMethod.jobsGet: AutomationJobProjection.makeJobSummary(try job(call))
            case AutomationMethod.jobsItems: try await items(call)
            case AutomationMethod.jobsWait: try await wait(call, cancellation)
            case AutomationMethod.jobsCancel: try cancel(call)
            case AutomationMethod.jobsRetry: try await retry(call)
            default: throw AutomationFailure(.methodNotFound, "Unsupported automation method: \(request.method).")
            }
        }
    }

    private func job(_ call: AutomationCall) throws -> LibraryOperationTaskDescriptor {
        guard let job = call.session.operations.taskDescriptor(operationID: try call.parameters.uuid("jobID", required: true)!) else {
            throw AutomationParameterError.missingResource("jobID")
        }
        return job
    }

    /// An import's files. The library keeps them longer than the list of
    /// recent jobs, so the import's own ID works as well.
    private func items(_ call: AutomationCall) async throws -> AutomationJobItemsResult {
        let parameters = call.parameters, id = try parameters.uuid("jobID", required: true)!, state = try parameters.string("state")
        let offset = try parameters.integer("offset", default: 0), limit = try parameters.integer("limit", default: 200)
        guard offset >= 0, (1...500).contains(limit) else { throw AutomationParameterError.outOfRange("offset/limit") }
        if let state, !["succeeded", "skipped", "failed"].contains(state) { throw AutomationParameterError.invalidValue("state") }
        var key = id.uuidString
        if let job = call.session.operations.taskDescriptor(operationID: id) {
            guard case .object(let result)? = job.result, case .string(let importID)? = result["importID"] else {
                guard job.kind == .importFiles, !job.state.isTerminal else { throw AutomationFailure(.invalidRequest, "This Job has no list of files.") }
                throw AutomationFailure(.conflict, "The import is still running; its files are listed once it has finished.", retryable: true)
            }
            key = importID
        }
        guard let page = try await call.session.read({ [key] in try $0.jobItems(key, state: state, offset: offset, limit: limit) }) else {
            throw AutomationParameterError.missingResource("jobID")
        }
        return AutomationJobItemsResult(
            jobID: id,
            items: page.items.map {
                AutomationJobItem(index: $0.seq, filePath: $0.path, state: $0.state, trackIDs: $0.trackIDs.map(AutomationLibraryQueries.uuid), message: $0.error)
            },
            total: page.total, offset: offset, limit: limit)
    }

    private func wait(_ call: AutomationCall, _ cancellation: AutomationIPCCancellationToken?) async throws -> AutomationJobWaitResult {
        let timeout = try call.parameters.integer("timeoutMs", default: 20_000), started = Date()
        guard (0...25_000).contains(timeout) else { throw AutomationParameterError.outOfRange("timeoutMs") }
        let asked = started.addingTimeInterval(Double(timeout) / 1000), limit = call.request.context.deadline, deadline = min(asked, limit ?? asked)
        while true {
            guard cancellation?.isCancelled != true, !Task.isCancelled else {
                throw AutomationFailure(.serverUnavailable, "The Job wait was cancelled. The Job continues running.", retryable: true)
            }
            guard call.session.isOpen else { throw StoreLibrarySessionError.closed }
            let job = try job(call), left = deadline.timeIntervalSinceNow
            if job.state.isTerminal || left <= 0 {
                return AutomationJobWaitResult(
                    job: AutomationJobProjection.makeJobSummary(job), completed: job.state.isTerminal, timedOut: !job.state.isTerminal,
                    deadlineReached: !job.state.isTerminal && (limit.map { $0 < asked } ?? false), waitedMs: Int(Date().timeIntervalSince(started) * 1000))
            }
            try? await Task.sleep(for: .milliseconds(min(200, max(1, Int(left * 1000)))))
        }
    }

    private func cancel(_ call: AutomationCall) throws -> AutomationJSONValue {
        let job = try job(call)
        guard call.session.operations.cancel(operationID: job.id) else { throw AutomationParameterError.missingResource("jobID") }
        return .object(["jobID": .string(job.id.uuidString), "cancelRequested": .boolean(true)])
    }

    private func retry(_ call: AutomationCall) async throws -> AutomationJobRetryResult {
        let old = try job(call), session = call.session, hasFiles = call.parameters.values["filePaths"] != nil
        guard let spec = old.retrySpec, [.failed, .partialFailure, .cancelled].contains(old.state) else { throw AutomationParameterError.invalidValue("jobID") }
        guard hasFiles == (spec.kind == .libraryImport) else { throw AutomationParameterError.invalidValue("filePaths") }
        let job: LibraryOperationTaskDescriptor?
        let message: String
        switch spec.kind {
        case .dspScriptTest:
            job = try await AutomationDSPScriptsHandler(appSession: call.appSession).retryTestJob(old, session: session)
            message = "Script fixture retry accepted for the unchanged source revision."
        case .libraryImport:
            if let playlist = spec.targetPlaylistID { _ = try await call.playlist(playlist) }
            let selection = LibraryInitialImportSelection(urls: try await call.readable(try call.importFiles()))
            defer { selection.release() }
            job = await session.retryJob(old.id, selection: selection)
            message = "Import retry accepted with the caller-supplied file paths; query jobs.get for the new Job's progress."
        default:
            job = await session.retryJob(old.id)
            message = "Job retry accepted; query jobs.get for the new Job's progress."
        }
        guard let job else { throw AutomationFailure.jobNotAccepted }
        return AutomationJobRetryResult(originalJobID: old.id, accepted: true, job: AutomationJobProjection.makeJobSummary(job), message: message)
    }
}
