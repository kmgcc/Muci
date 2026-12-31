import CryptoKit
import Foundation
import MuciAudio
import MuciLibraryStore
import MuciModels
import MuciPlayer
import PlayerAutomationProtocol

/// Settings a client may read and change, and how audio is played.
@MainActor
struct AutomationSettingsHandler {
    private weak var appSession: AppSessionHost?
    private let sessionAccess: AutomationSessionAccess

    init(appSession: AppSessionHost?) {
        self.appSession = appSession
        sessionAccess = AutomationSessionAccess(appSession: appSession)
    }

    func handle(_ request: AutomationRequest) async -> AutomationResponse {
        switch request.method {
        case AutomationMethod.audioGet:
            return await sessionAccess.respondWithoutLibrary(request) { app, parameters in try audio(app, parameters, session: sessionAccess.activeSession(for: request)) }
        case AutomationMethod.audioPatch:
            return await sessionAccess.respondWithoutLibrary(request) { app, parameters in try patchAudio(app, parameters, session: sessionAccess.activeSession(for: request)) }
        default:
            return await sessionAccess.respond(request) { call in
                switch request.method {
                case AutomationMethod.settingsGet:
                    let values = try await values(call)
                    return AutomationSettingsResult(libraryID: call.libraryID, values: values, revision: automationSettingsRevision(values),
                                                    message: "Only persistent settings with an App-owned automation contract are returned.")
                case AutomationMethod.settingsPatch: return try await patch(call)
                case AutomationMethod.settingsSchema: return try schema(call)
                case AutomationMethod.settingsValidate: return try await validate(call)
                case AutomationMethod.settingsReset: return try await reset(call)
                default: throw AutomationFailure(.methodNotFound, "Unsupported automation method: \(request.method).")
                }
            }
        }
    }

    // MARK: Settings

    private static let policyKey = "referencedTrackDeletePolicy"
    private static let placementKey = StoreLibrarySession.importPlacementKey
    private static let folderKey = StoreLibrarySession.importFolderKey
    private static let scanKey = StoreSyncService.automaticKey
    private static let backupKey = LibraryStore.automaticBackupKey

    private func values(_ call: AutomationCall) async throws -> [String: AutomationJSONValue] {
        var values = automationSettingsValues(try await call.session.deletePolicy())
        values[Self.scanKey] = .boolean(call.session.sync?.isAutomatic ?? true)
        values[Self.backupKey] = .boolean(try await call.session.backsUpAutomatically())
        values[Self.placementKey] = .string(await call.session.importPlacement().rawValue)
        values[Self.folderKey] = try await call.session.importFolder().map { AutomationJSONValue.string($0.id) } ?? AutomationJSONValue.null
        return values
    }

    /// The library's own switches.
    private func applyLibrarySettings(_ values: [String: AutomationJSONValue], _ session: StoreLibrarySession) async throws {
        if case .boolean(let enabled)? = values[Self.scanKey] { try await session.sync?.setAutomatic(enabled) }
        if case .string(let raw)? = values[Self.placementKey], let placement = ImportFilePlacement(rawValue: raw) { try await session.setImportPlacement(placement) }
        if case .string(let id)? = values[Self.folderKey] { try await session.setImportFolder(id) }
        if case .boolean(let enabled)? = values[Self.backupKey] { try await session.setBacksUpAutomatically(enabled) }
    }

    /// The settings as the client saw them.
    private func expected(_ call: AutomationCall) async throws -> [String: AutomationJSONValue] {
        let values = try await values(call)
        try call.expect(try call.parameters.string("expectedRevision"), is: automationSettingsRevision(values), message: Self.conflict)
        return values
    }

    private static let conflict = "The persistent automation settings changed since they were queried."

    private func patch(_ call: AutomationCall) async throws -> AutomationSettingsResult {
        let requested = try call.parameters.object("values") ?? [:]
        guard !requested.isEmpty else { throw AutomationParameterError.invalidValue("values") }
        let normalized = normalizeAutomationSettings(requested, referencedLibrary: !call.session.isManaged)
        if let issue = normalized.issues.first { throw AutomationParameterError.invalidValue(issue) }
        if case .string(let id)? = normalized.values[Self.folderKey] {
            let sources = try await call.session.read { try $0.sources().value }
            guard sources.contains(where: { $0.id == id && $0.kind == .directory }) else {
                throw AutomationParameterError.invalidValue("\(Self.folderKey) must be the ID of a directory Source.")
            }
        }
        let current = try await expected(call), next = current.merging(normalized.values) { $1 }, dryRun = try call.dryRun()
        if !dryRun {
            if case .string(let raw)? = normalized.values[Self.policyKey], let policy = ReferencedTrackDeletePolicy(rawValue: raw), current[Self.policyKey] != .string(raw) {
                if policy == .recycleSource {
                    try await call.confirmed(details: .object(["setting": .string(Self.policyKey), "value": .string(raw)]),
                                             title: "更改引用歌曲的删除方式？", text: "以后删除引用歌曲时，来源文件会移到废纸篓。")
                }
                try await call.session.setDeletePolicy(policy)
            }
            let move = AutomationJSONValue.string(ImportFilePlacement.move.rawValue)
            if normalized.values[Self.placementKey] == move, current[Self.placementKey] != move {
                try await call.confirmed(details: .object(["setting": .string(Self.placementKey), "value": move]),
                                         title: "更改导入歌曲的方式？", text: "以后导入歌曲时，原文件会移到存放位置。")
            }
            try await applyLibrarySettings(normalized.values, call.session)
            applyGlobalAutomationSettings(normalized.values)
        }
        return AutomationSettingsResult(libraryID: call.libraryID, values: next, revision: automationSettingsRevision(next), applied: !dryRun, dryRun: dryRun,
                                        message: dryRun ? "Preview only. No persistent setting was changed." : "Persistent automation settings updated by the App.")
    }

    private func validate(_ call: AutomationCall) async throws -> AutomationJSONValue {
        let found = normalizeAutomationSettings(try call.parameters.object("values") ?? [:], referencedLibrary: !call.session.isManaged)
        return .object([
            "valid": .boolean(found.issues.isEmpty), "libraryID": .string(call.libraryID.uuidString),
            "currentRevision": .string(automationSettingsRevision(try await values(call))), "normalizedValues": .object(found.values),
            "issues": .array(found.issues.map(AutomationJSONValue.string)),
        ])
    }

    private func reset(_ call: AutomationCall) async throws -> AutomationSettingsResult {
        let current = try await expected(call), dryRun = try call.dryRun()
        var next = defaultAutomationGlobalSettings
        next[Self.policyKey] = call.session.isManaged ? current[Self.policyKey] : .string(ReferencedTrackDeletePolicy.onlyLibrary.rawValue)
        next[Self.scanKey] = call.session.isManaged ? current[Self.scanKey] : .boolean(true)
        next[Self.backupKey] = .boolean(true)
        next[Self.placementKey] = .string(ImportFilePlacement.inPlace.rawValue)
        next[Self.folderKey] = current[Self.folderKey]
        if !dryRun {
            if !call.session.isManaged { try await call.session.setDeletePolicy(.onlyLibrary) }
            try await applyLibrarySettings(next, call.session)
            applyGlobalAutomationSettings(defaultAutomationGlobalSettings)
        }
        return AutomationSettingsResult(
            libraryID: call.libraryID, values: next, revision: automationSettingsRevision(next), applied: !dryRun, dryRun: dryRun,
            message: dryRun ? "Preview only. No persistent setting was changed." : "Supported settings were reset to their documented defaults.")
    }

    private func schema(_ call: AutomationCall) throws -> AutomationJSONValue {
        guard AutomationResponseSupport.isEmptyParameters(call.request.params) else { throw AutomationParameterError.unknown(Array(call.parameters.values.keys)) }
        return .object([
            "libraryID": .string(call.libraryID.uuidString),
            "settings": .object([
                "referencedTrackDeletePolicy": .object([
                    "type": .string("string"),
                    "allowedValues": .array([
                        .string(ReferencedTrackDeletePolicy.onlyLibrary.rawValue),
                        .string(ReferencedTrackDeletePolicy.recycleSource.rawValue)
                    ]),
                    "default": .string(ReferencedTrackDeletePolicy.onlyLibrary.rawValue),
                    "appliesTo": .string("referenced library"),
                    "risk": .string("recycleSource may move original files to Trash when tracks are deleted")
                ]),
                Self.placementKey: .object([
                    "type": .string("string"),
                    "allowedValues": .array(ImportFilePlacement.allCases.map { .string($0.rawValue) }),
                    "default": .string(ImportFilePlacement.inPlace.rawValue),
                    "appliesTo": .string("referenced library"),
                    "description": .string("Copy or move imported files into the importFolderSourceID Source first. Files inside a directory Source stay where they are."),
                    "risk": .string("move takes original files away from their folders")
                ]),
                Self.folderKey: .object([
                    "type": .string("string"),
                    "default": .null,
                    "appliesTo": .string("referenced library"),
                    "description": .string("ID of the directory Source that receives copied or moved files. The only directory Source is used while none is chosen.")
                ]),
                Self.scanKey: .object([
                    "type": .string("boolean"),
                    "default": .boolean(true),
                    "appliesTo": .string("referenced library"),
                    "description": .string("Follow the Library's Sources and pick up new, moved and removed files. source.setMonitorPolicy decides for one Source.")
                ]),
                Self.backupKey: .object([
                    "type": .string("boolean"),
                    "default": .boolean(true),
                    "appliesTo": .string("library"),
                    "description": .string("Back up the Library database at most once a day while idle, and only after changes.")
                ]),
                "motionArtworkFetchEnabled": .object([
                    "type": .string("boolean"),
                    "default": .boolean(true),
                    "appliesTo": .string("app"),
                    "description": .string("Look up and download motion artwork automatically. Saved motion artwork stays either way.")
                ]),
                "deferImportEnrichment": .object([
                    "type": .string("boolean"),
                    "default": .boolean(true),
                    "appliesTo": .string("app"),
                    "description": .string("When true, imported Tracks become visible while enrichment continues in the background.")
                ]),
                "globalArtworkTintEnabled": .object([
                    "type": .string("boolean"),
                    "default": .boolean(true),
                    "appliesTo": .string("app")
                ]),
                "audioVisualizationHDREnabled": .object([
                    "type": .string("boolean"),
                    "default": .boolean(true),
                    "appliesTo": .string("app")
                ]),
                "dockProgressVisible": .object([
                    "type": .string("boolean"),
                    "default": .boolean(true),
                    "appliesTo": .string("app")
                ]),
                "appearanceMode": .object([
                    "type": .string("string"),
                    "allowedValues": .array([.string("system"), .string("light"), .string("dark")]),
                    "default": .string("system"),
                    "appliesTo": .string("app")
                ])
            ])
        ])
    }

    // MARK: Audio

    private func audio(_ app: AppSessionHost, _ parameters: AutomationParameters, session: StoreLibrarySession?) throws -> AutomationSettingsResult {
        guard parameters.values.isEmpty else { throw AutomationParameterError.unknown(Array(parameters.values.keys)) }
        let audio = app.automationAudioSettings()
        let output = AudioOutputLatencyMonitor.currentSnapshot()
        let activeOutput = AudioOutputLatencyMonitor.currentSnapshot(
            forDeviceUID: audio.outputDeviceUID
        )
        let outputDevices = AudioOutputLatencyMonitor.availableOutputDevices().map { device in
            AutomationJSONValue.object([
                "id": .string(device.id),
                "name": .string(device.name),
                "sampleRateHz": .number(device.sampleRate),
                "isBluetooth": .boolean(device.isBluetooth),
                "isSystemDefault": .boolean(device.isDefault)
            ])
        }
        var values: [String: AutomationJSONValue] = [
            "gaplessSchedulingEnabled": .boolean(audio.gaplessSchedulingEnabled),
            "aacGaplessTrimEnabled": .boolean(audio.aacGaplessTrimEnabled),
            "outputDeviceID": audio.outputDeviceUID.map {
                AutomationJSONValue.string(AudioOutputLatencyMonitor.stableDeviceID(for: $0))
            } ?? .null,
            "availableOutputDevices": .array(outputDevices),
            "currentSystemOutput": .object([
                "available": .boolean(output.sampleRate > 0),
                "name": .string(output.deviceName),
                "sampleRateHz": .number(output.sampleRate),
                "reportedLatencySeconds": .number(output.seconds),
                "isBluetooth": .boolean(output.isBluetooth)
            ]),
            "activeOutput": .object([
                "available": .boolean(activeOutput.sampleRate > 0),
                "id": activeOutput.deviceUID.map {
                    AutomationJSONValue.string(AudioOutputLatencyMonitor.stableDeviceID(for: $0))
                } ?? .null,
                "name": .string(activeOutput.deviceName),
                "sampleRateHz": .number(activeOutput.sampleRate),
                "reportedLatencySeconds": .number(activeOutput.seconds),
                "isBluetooth": .boolean(activeOutput.isBluetooth)
            ])
        ]
        values.merge(processingValues(app.audioProcessingGlobalsController.configuration)) { _, new in new }
        values["processingRuntime"] = try? encodeProcessing(app.audioProcessingGlobalsController.runtimeState)
        values["normalization"] = session?.playback.map { .object($0.audioNormalizationState) } ?? .null
        return AutomationSettingsResult(
            libraryID: session?.context.id,
            values: values,
            revision: automationAudioRevision(
                audio.gaplessSchedulingEnabled,
                audio.aacGaplessTrimEnabled,
                audio.outputDeviceUID
            ),
            message: "Persistent audio scheduling and preferred output settings, available output devices, and current route telemetry. Device availability may change independently of the settings revision."
        )
    }

    private func patchAudio(_ app: AppSessionHost, _ parameters: AutomationParameters, session: StoreLibrarySession?) throws -> AutomationSettingsResult {
        let requested = try parameters.object("values") ?? [:]
        guard !requested.isEmpty,
              Set(requested.keys).isSubset(of: ["gaplessSchedulingEnabled", "aacGaplessTrimEnabled", "outputDeviceID", "fade", "loudness"]) else {
            throw AutomationParameterError.invalidValue("values")
        }
        func boolValue(_ key: String) throws -> Bool? {
            guard let value = requested[key] else { return nil }
            guard case .boolean(let enabled) = value else { throw AutomationParameterError.invalidValue("values.\(key)") }
            return enabled
        }
        let gapless = try boolValue("gaplessSchedulingEnabled")
        let aacTrim = try boolValue("aacGaplessTrimEnabled")
        let requestedOutputDeviceUID: String??
        if let rawOutputDeviceID = requested["outputDeviceID"] {
            switch rawOutputDeviceID {
            case .null:
                requestedOutputDeviceUID = .some(nil)
            case .string(let deviceID) where !deviceID.isEmpty:
                guard let device = AudioOutputLatencyMonitor.availableOutputDevices().first(where: {
                    $0.id == deviceID
                }) else {
                    throw AutomationParameterError.invalidValue("values.outputDeviceID")
                }
                requestedOutputDeviceUID = .some(device.uniqueID)
            default:
                throw AutomationParameterError.invalidValue("values.outputDeviceID")
            }
        } else {
            requestedOutputDeviceUID = nil
        }
        let current = app.automationAudioSettings()
        let expectedRevision = try parameters.string("expectedRevision")
        let currentRevision = automationAudioRevision(
            current.gaplessSchedulingEnabled,
            current.aacGaplessTrimEnabled,
            current.outputDeviceUID
        )
        if let expectedRevision, expectedRevision != currentRevision {
            throw AutomationFailure.conflict(expected: expectedRevision, actual: currentRevision, message: Self.conflict)
        }
        let owner = app.audioProcessingGlobalsController
        let candidate = try processingCandidate(requested, current: owner.configuration)
        _ = try owner.apply(candidate, expectedRevision: owner.revisionString, dryRun: true)
        let nextGapless = gapless ?? current.gaplessSchedulingEnabled
        let nextAACTrim = aacTrim ?? current.aacGaplessTrimEnabled
        let nextOutputDeviceUID = requestedOutputDeviceUID ?? current.outputDeviceUID
        let dryRun = try parameters.boolean("dryRun", default: false)
        if !dryRun, candidate != owner.configuration { _ = try owner.apply(candidate, expectedRevision: owner.revisionString) }
        let next = dryRun
            ? (
                gaplessSchedulingEnabled: nextGapless,
                aacGaplessTrimEnabled: nextAACTrim,
                outputDeviceUID: nextOutputDeviceUID
            )
            : app.updateAutomationAudioSettings(
                gaplessSchedulingEnabled: gapless,
                aacGaplessTrimEnabled: aacTrim,
                outputDeviceUID: requestedOutputDeviceUID
            )
        var values: [String: AutomationJSONValue] = [
            "gaplessSchedulingEnabled": .boolean(next.gaplessSchedulingEnabled),
            "aacGaplessTrimEnabled": .boolean(next.aacGaplessTrimEnabled),
            "outputDeviceID": next.outputDeviceUID.map {
                AutomationJSONValue.string(AudioOutputLatencyMonitor.stableDeviceID(for: $0))
            } ?? .null
        ]
        values.merge(processingValues(candidate)) { _, new in new }
        return AutomationSettingsResult(
            libraryID: session?.context.id,
            values: values,
            revision: automationAudioRevision(
                next.gaplessSchedulingEnabled,
                next.aacGaplessTrimEnabled,
                next.outputDeviceUID, globals: candidate
            ),
            applied: !dryRun,
            dryRun: dryRun,
            message: dryRun ? "Preview only. No audio setting was changed." : "Audio settings updated."
        )
    }

    private var defaultAutomationGlobalSettings: [String: AutomationJSONValue] {
        [
            "deferImportEnrichment": .boolean(true),
            "motionArtworkFetchEnabled": .boolean(true),
            "globalArtworkTintEnabled": .boolean(true),
            "audioVisualizationHDREnabled": .boolean(true),
            "dockProgressVisible": .boolean(true),
            "appearanceMode": .string("system")
        ]
    }

    private func automationSettingsValues(
        _ policy: ReferencedTrackDeletePolicy
    ) -> [String: AutomationJSONValue] {
        let appSettings = AppSettings.shared
        return [
            "referencedTrackDeletePolicy": .string(policy.rawValue),
            "deferImportEnrichment": .boolean(appSettings.deferImportEnrichment),
            "motionArtworkFetchEnabled": .boolean(appSettings.motionArtworkFetchEnabled),
            "globalArtworkTintEnabled": .boolean(appSettings.globalArtworkTintEnabled),
            "audioVisualizationHDREnabled": .boolean(appSettings.audioVisualizationHDREnabled),
            "dockProgressVisible": .boolean(appSettings.dockProgressVisible),
            "appearanceMode": .string(appSettings.appearanceMode.rawValue)
        ]
    }

    private func normalizeAutomationSettings(
        _ requested: [String: AutomationJSONValue],
        referencedLibrary: Bool
    ) -> (values: [String: AutomationJSONValue], issues: [String]) {
        let supported = Set([
            Self.policyKey,
            Self.placementKey,
            Self.folderKey,
            Self.scanKey,
            Self.backupKey,
            "deferImportEnrichment",
            "motionArtworkFetchEnabled",
            "globalArtworkTintEnabled",
            "audioVisualizationHDREnabled",
            "dockProgressVisible",
            "appearanceMode"
        ])
        var normalized: [String: AutomationJSONValue] = [:]
        var issues: [String] = []
        if requested.isEmpty {
            issues.append("values must contain at least one supported setting.")
        }
        for (key, value) in requested {
            guard supported.contains(key) else {
                issues.append("Unsupported setting: \(key).")
                continue
            }
            switch key {
            case "referencedTrackDeletePolicy":
                guard referencedLibrary else {
                    issues.append("referencedTrackDeletePolicy applies only to a referenced library.")
                    continue
                }
                if case .string(let rawValue) = value,
                   let policy = ReferencedTrackDeletePolicy(rawValue: rawValue) {
                    normalized[key] = .string(policy.rawValue)
                } else {
                    issues.append("referencedTrackDeletePolicy must be onlyLibrary or recycleSource.")
                }
            case Self.scanKey where !referencedLibrary, Self.placementKey where !referencedLibrary, Self.folderKey where !referencedLibrary:
                issues.append("\(key) applies only to a referenced library.")
            case Self.placementKey:
                if case .string(let rawValue) = value, ImportFilePlacement(rawValue: rawValue) != nil {
                    normalized[key] = value
                } else {
                    issues.append("\(key) must be inPlace, copy or move.")
                }
            case Self.folderKey:
                if case .string = value {
                    normalized[key] = value
                } else {
                    issues.append("\(key) must be the ID of a directory Source.")
                }
            case Self.scanKey, Self.backupKey, "motionArtworkFetchEnabled",
                 "deferImportEnrichment", "globalArtworkTintEnabled",
                 "audioVisualizationHDREnabled", "dockProgressVisible":
                if case .boolean = value {
                    normalized[key] = value
                } else {
                    issues.append("\(key) must be a boolean.")
                }
            case "appearanceMode":
                if case .string(let rawValue) = value,
                   AppSettings.AppearanceMode(rawValue: rawValue) != nil {
                    normalized[key] = .string(rawValue)
                } else {
                    issues.append("appearanceMode must be system, light or dark.")
                }
            default:
                break
            }
        }
        return (normalized, issues)
    }

    private func applyGlobalAutomationSettings(_ values: [String: AutomationJSONValue]) {
        let settings = AppSettings.shared
        for (key, value) in values {
            switch (key, value) {
            case ("deferImportEnrichment", .boolean(let enabled)):
                settings.deferImportEnrichment = enabled
            case ("motionArtworkFetchEnabled", .boolean(let enabled)):
                settings.motionArtworkFetchEnabled = enabled
            case ("globalArtworkTintEnabled", .boolean(let enabled)):
                settings.globalArtworkTintEnabled = enabled
            case ("audioVisualizationHDREnabled", .boolean(let enabled)):
                settings.audioVisualizationHDREnabled = enabled
            case ("dockProgressVisible", .boolean(let enabled)):
                settings.dockProgressVisible = enabled
            case ("appearanceMode", .string(let rawValue)):
                if let mode = AppSettings.AppearanceMode(rawValue: rawValue) {
                    settings.appearanceMode = mode
                }
            default:
                continue
            }
        }
    }

    private func automationSettingsRevision(
        _ values: [String: AutomationJSONValue]
    ) -> String {
        guard let data = try? AutomationWireCoding.encoder().encode(AutomationJSONValue.object(values)) else {
            return "settings-v2-unavailable"
        }
        let digest = SHA256.hash(data: data)
            .prefix(8)
            .map { String(format: "%02x", $0) }
            .joined()
        return "settings-v2-\(digest)"
    }

    private func encodeProcessing<T: Encodable>(_ value: T) throws -> AutomationJSONValue {
        try AutomationWireCoding.decoder().decode(AutomationJSONValue.self, from: AutomationWireCoding.encoder().encode(value))
    }

    private func processingValues(_ value: AudioProcessingGlobals) -> [String: AutomationJSONValue] {
        ["fade": (try? encodeProcessing(value.fade)) ?? .null,
         "loudness": (try? encodeProcessing(value.loudness)) ?? .null]
    }

    private func processingCandidate(_ requested: [String: AutomationJSONValue], current: AudioProcessingGlobals) throws -> AudioProcessingGlobals {
        guard case .object(var values) = try encodeProcessing(current) else { throw AutomationParameterError.invalidShape }
        for key in ["fade", "loudness"] {
            if let raw = requested[key] {
                guard case .object(let patch) = raw, case .object(var base) = values[key],
                      Set(patch.keys).isSubset(of: Set(base.keys)) else { throw AutomationParameterError.invalidValue("values.\(key)") }
                base.merge(patch) { _, next in next }
                values[key] = .object(base)
            }
        }
        // Decoding clamps a stored target; an explicit request outside the
        // range is rejected instead of being silently moved.
        if case .object(let loudness)? = values["loudness"], case .number(let target)? = loudness["targetLUFS"],
           !AudioLoudnessConfiguration.targetRange.contains(target) {
            throw AutomationParameterError.invalidValue("values.loudness.targetLUFS")
        }
        return try JSONDecoder().decode(AudioProcessingGlobals.self, from: AutomationWireCoding.encoder().encode(AutomationJSONValue.object(values)))
    }

    private func automationAudioRevision(
        _ gaplessEnabled: Bool,
        _ aacTrimEnabled: Bool,
        _ outputDeviceID: String?,
        globals: AudioProcessingGlobals? = nil
    ) -> String {
        let globalsData = (try? AutomationWireCoding.encoder().encode(globals ?? appSession?.audioProcessingGlobalsController.configuration ?? AudioProcessingGlobals())) ?? Data()
        let value = "\(gaplessEnabled ? 1 : 0)|\(aacTrimEnabled ? 1 : 0)|\(outputDeviceID ?? "default")"
        let digest = SHA256.hash(data: Data(value.utf8) + globalsData)
            .prefix(8)
            .map { String(format: "%02x", $0) }
            .joined()
        return "audio-v2-\(digest)"
    }
}
