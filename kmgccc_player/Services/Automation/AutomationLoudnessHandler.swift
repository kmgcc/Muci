import Foundation
import MuciLibraryStore
import MuciPlayer
import PlayerAutomationProtocol

/// Measured loudness, and measuring on request.
@MainActor
struct AutomationLoudnessHandler {
    private let sessionAccess: AutomationSessionAccess

    init(appSession: AppSessionHost?) {
        sessionAccess = AutomationSessionAccess(appSession: appSession)
    }

    func handle(_ request: AutomationRequest) async -> AutomationResponse {
        await sessionAccess.respond(request) { call in
            switch request.method {
            case AutomationMethod.audioLoudnessGet: try await get(call)
            case AutomationMethod.audioLoudnessAnalyze: try await analyze(call)
            default: throw AutomationFailure(.methodNotFound, "Unsupported automation method: \(request.method).")
            }
        }
    }

    private func loudness(_ call: AutomationCall) throws -> StoreLoudnessService {
        guard let loudness = call.session.work?.loudness else { throw StoreLibrarySessionError.closed }
        return loudness
    }

    private func requireKnown(_ ids: [UUID], _ call: AutomationCall) async throws {
        let known = try await call.session.read { try $0.existingTrackIDs(ids.map(\.uuidString)) }
        guard ids.allSatisfy({ known.contains($0.uuidString) }) else { throw AutomationParameterError.invalidValue("trackIDs") }
    }

    private func get(_ call: AutomationCall) async throws -> AutomationJSONValue {
        let parameters = call.parameters
        var ids = try parameters.uuidArray("trackIDs", maximumCount: 200)
        let offset = try parameters.integer("offset", default: 0), limit = try parameters.integer("limit", default: 100)
        guard (0...1_000_000).contains(offset), (1...200).contains(limit) else { throw AutomationParameterError.outOfRange("pagination") }
        let includesHistogram = try parameters.boolean("includeEnergyHistogram", default: false)
        var next: Int?
        if ids.isEmpty {
            let all = try await call.session.read { try $0.trackIDs(matching: .all([])).value }
            ids = all.dropFirst(offset).prefix(limit).map(AutomationLibraryQueries.uuid)
            if offset + ids.count < all.count { next = offset + ids.count }
        } else {
            try await requireKnown(ids, call)
        }
        let records = await (try loudness(call)).records(ids), asked = ids, following = next, state = try call.playback.audioNormalizationState
        return try await offMain {
            var encoded = try AutomationWireCoding.decoder().decode([AutomationJSONValue].self, from: AutomationWireCoding.encoder().encode(asked.compactMap { records[$0] }))
            if !includesHistogram {
                encoded = encoded.map { item in
                    guard case .object(var fields) = item, case .object(var measurement)? = fields["measurement"] else { return item }
                    measurement["gatedBlockEnergyHistogram"] = nil
                    fields["measurement"] = .object(measurement)
                    return .object(fields)
                }
            }
            func list(_ ids: [UUID]) -> AutomationJSONValue { .array(ids.map { .string($0.uuidString) }) }
            return .object([
                "records": .array(encoded), "nextOffset": following.map { .number(Double($0)) } ?? .null, "requestedTrackIDs": list(asked),
                "missingTrackIDs": list(asked.filter { records[$0] == nil }), "validity": .string("cachedSnapshot; playback verifies source identity before use"),
                "currentNormalization": .object(state),
            ])
        }
    }

    private func analyze(_ call: AutomationCall) async throws -> AutomationJSONValue {
        let ids = try call.parameters.uuidArray("trackIDs", required: true, maximumCount: 5_000)
        try await requireKnown(ids, call)
        guard try !call.dryRun() else {
            return .object(["dryRun": .boolean(true), "applied": .boolean(false), "trackCount": .number(Double(ids.count)), "currentPlaybackUnchanged": .boolean(true)])
        }
        guard let job = try loudness(call).startMeasuring(ids) else {
            throw AutomationFailure(.conflict, "The library cannot accept a loudness scan now.", retryable: true)
        }
        return .object(["job": AutomationResponseSupport.jsonValue(for: AutomationJobProjection.makeJobSummary(job)) ?? .null, "currentPlaybackUnchanged": .boolean(true)])
    }
}
