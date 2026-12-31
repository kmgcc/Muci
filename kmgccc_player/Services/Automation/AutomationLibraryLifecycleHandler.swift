import Foundation
import MuciLibraryStore
import MuciModels
import MuciPlayer
import PlayerAutomationProtocol

/// The list of libraries and what changes it: the same `LibraryManager` the
/// setup window uses. A switch runs to its end even when the client gives up.
@MainActor
struct AutomationLibraryLifecycleHandler {
    private let sessionAccess: AutomationSessionAccess

    init(appSession: AppSessionHost?) {
        sessionAccess = AutomationSessionAccess(appSession: appSession)
    }

    static let methods: Set<String> = [
        AutomationMethod.libraryList, AutomationMethod.libraryGet, AutomationMethod.libraryCreate, AutomationMethod.libraryOpen,
        AutomationMethod.librarySwitch, AutomationMethod.libraryRename, AutomationMethod.libraryRelocate, AutomationMethod.libraryRemove,
        AutomationMethod.libraryMigrationStatus, AutomationMethod.libraryMigrationStart, AutomationMethod.libraryMigrationReport,
    ]

    func handle(_ request: AutomationRequest) async -> AutomationResponse {
        await sessionAccess.respondWithoutLibrary(request) { appSession, parameters in
            let change = Change(request: request, appSession: appSession, parameters: parameters)
            switch request.method {
            case AutomationMethod.libraryList:
                guard AutomationResponseSupport.isEmptyParameters(request.params) else { throw AutomationParameterError.unknown(Array(parameters.values.keys)) }
                return AutomationLibraryListResult(libraries: await change.summaries(), activeLibraryID: change.activeID)
            case AutomationMethod.libraryGet:
                let id = try parameters.uuid("libraryID", required: true)!
                guard let library = await change.summaries().first(where: { $0.id == id }) else { throw LibraryManagerError.notRegistered }
                return AutomationLibraryGetResult(library: library, activeLibraryID: change.activeID)
            case AutomationMethod.libraryCreate: return try await change.create()
            case AutomationMethod.libraryOpen: return try await change.open()
            case AutomationMethod.librarySwitch: return try await change.switchLibrary()
            case AutomationMethod.libraryRename: return try await change.rename()
            case AutomationMethod.libraryRelocate: return try await change.relocate()
            case AutomationMethod.libraryRemove: return try await change.remove()
            case AutomationMethod.libraryMigrationStatus:
                guard AutomationResponseSupport.isEmptyParameters(request.params) else { throw AutomationParameterError.unknown(Array(parameters.values.keys)) }
                return await change.migrationStatus()
            case AutomationMethod.libraryMigrationStart: return try await change.startMigration()
            case AutomationMethod.libraryMigrationReport: return try await change.migrationReport()
            default: throw AutomationFailure(.methodNotFound, "Unsupported automation method: \(request.method).")
            }
        }
    }

    /// One lifecycle request.
    @MainActor
    private struct Change {
        let request: AutomationRequest
        let appSession: AppSessionHost
        let parameters: AutomationParameters

        var libraries: LibraryManager { appSession.libraries }
        var activeID: UUID? { libraries.registry.activeLibraryID.flatMap(UUID.init(uuidString:)) }

        func summary(_ entry: LibraryManager.Entry) -> AutomationLibrarySummary {
            AutomationLibrarySummary(id: entry.uuid ?? UUID(), displayName: entry.displayName,
                                     mode: entry.mode.flatMap(AutomationLibraryMode.init(rawValue:)) ?? .managed, isActive: entry.uuid == activeID,
                                     format: entry.format)
        }

        /// The libraries of this App, then those of an older one that wait.
        func summaries() async -> [AutomationLibrarySummary] {
            let current = libraries.libraries.map(summary)
            let known = Set(current.map(\.id))
            await libraries.findLegacyLibraries()
            return current + libraries.legacyLibraries.compactMap { library in
                guard !library.isMigrated, let id = UUID(uuidString: library.id), !known.contains(id) else { return nil }
                return AutomationLibrarySummary(id: id, displayName: library.name, mode: library.mode.flatMap { AutomationLibraryMode(rawValue: $0.rawValue) } ?? .managed,
                                                isActive: false, format: "legacy", migration: "required")
            }
        }

        private func target() throws -> LibraryManager.Entry {
            let id = try parameters.uuid("libraryID", required: true)!
            guard let entry = libraries.library(id) else { throw LibraryManagerError.notRegistered }
            return entry
        }

        private func name() throws -> String {
            let name = try parameters.string("displayName", required: true)!.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, name.count <= 255 else { throw AutomationParameterError.outOfRange("displayName") }
            return name
        }

        private func path(_ key: String) throws -> String? {
            try parameters.string(key).map { AutomationInteraction.expandPath($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        }

        private var isDryRun: Bool { get throws { try parameters.boolean("dryRun", default: false) } }

        private func result(applied: Bool, dryRun: Bool = false, confirmed: Bool = false, id: UUID? = nil, path: String? = nil,
                            unavailable: [UUID] = [], _ message: String) -> AutomationLibraryLifecycleResult {
            let entry = id.flatMap(libraries.library)
            return AutomationLibraryLifecycleResult(
                operation: request.method, applied: applied, dryRun: dryRun, confirmed: confirmed, libraryID: id, library: entry.map(summary),
                activeLibraryID: activeID, path: path ?? entry?.path, unavailableSourceIDs: unavailable, message: message)
        }

        private func confirm(_ message: String, _ details: [String: AutomationJSONValue] = [:], title: String, text: String) async throws {
            guard try parameters.boolean("confirm", default: false) else {
                throw AutomationFailure.confirmationRequired(message, details: .object(details.merging(["operation": .string(request.method)]) { first, _ in first }))
            }
            guard await AutomationInteraction.confirmDestructiveOperation(title: title, message: text) else { throw AutomationFailure.interactionCancelled }
        }

        /// A folder the listener agreed to, with its access held for `body`.
        private func chosenFolder<T>(_ requested: String?, title: String, prompt: String, creates: Bool, _ body: (URL) async throws -> T) async throws -> T {
            guard let url = await AutomationInteraction.requestLibraryDirectory(requestedPath: requested, title: title, prompt: prompt,
                                                                               allowsCreatingDirectories: creates) else {
                throw AutomationFailure.interactionCancelled
            }
            let selection = LibraryInitialImportSelection(urls: [url])
            defer { selection.release() }
            guard selection.hasUsableAccess else {
                throw AutomationFailure(.permissionDenied, "The selected library location could not be authorized; no library lifecycle mutation was applied.",
                                        details: .object(["path": .string(url.path), "reason": .string("securityScopedAccess")]))
            }
            return try await body(url)
        }

        private func unavailableSources(of session: StoreLibrarySession) async -> [UUID] {
            let sources = (try? await session.read { try $0.sources().value.filter { $0.kind == .directory }.map(\.id) }) ?? []
            return sources.filter { session.sourceURL($0) == nil }.compactMap(UUID.init(uuidString:))
        }

        func create() async throws -> AutomationLibraryLifecycleResult {
            let rawMode = try parameters.string("mode", required: true)!
            guard let mode = MusicLibraryMode(rawValue: rawMode), mode != .undecided else { throw AutomationParameterError.invalidValue("mode") }
            let name = try name(), parent = try path("parentPath")
            let findsFreeName = try parameters.boolean("allowAlternateDestinationWhenOccupied", default: false)
            if try isDryRun {
                return result(applied: false, dryRun: true, path: parent,
                              "Preview only. The App will ask for a parent folder, create the library root without overwriting unknown files, and activate the new library after confirm=true.")
            }
            try await confirm("创建资料库会切换当前资料库，需要 confirm=true，并由播放器在前台确认。",
                              ["mode": .string(mode.rawValue), "displayName": .string(name)], title: "创建并切换资料库？",
                              text: "要创建“\(name)”资料库并切换到它吗？当前播放会话将随之切换。")
            return try await chosenFolder(parent, title: "选择资料库位置", prompt: "选择", creates: true) { url in
                switch try await libraries.create(mode: mode, in: url, name: name, findsFreeName: findsFreeName) {
                case .created(let session):
                    return result(applied: true, confirmed: true, id: session.context.id, path: session.context.rootURL.path, "Library created and activated.")
                case .existing(let info, let root):
                    guard info.mode == mode.rawValue else {
                        throw AutomationFailure(.conflict, "A library already exists at the selected location with a different storage mode.", details: .object([
                            "libraryID": .string(info.id), "requestedMode": .string(mode.rawValue), "actualMode": .string(info.mode), "path": .string(root.path)]))
                    }
                    return result(applied: false, confirmed: true, id: UUID(uuidString: info.id), path: root.path,
                                  "A library already exists at the selected location; no new library was created.")
                }
            }
        }

        func open() async throws -> AutomationLibraryLifecycleResult {
            let requested = try path("path")
            if try isDryRun {
                return result(applied: false, dryRun: true, path: requested,
                              "Preview only. The App will ask for the existing library folder, register it if needed, and activate it after confirm=true.")
            }
            try await confirm("打开资料库会切换当前资料库，需要 confirm=true，并由播放器在前台确认。", title: "打开并切换资料库？",
                              text: "要打开所选资料库并切换到它吗？当前播放会话将随之切换。")
            return try await chosenFolder(requested, title: "选择现有资料库", prompt: "打开", creates: false) { url in
                let session = try await libraries.open(at: url)
                return result(applied: true, confirmed: true, id: session.context.id, unavailable: await unavailableSources(of: session), "Library opened and activated.")
            }
        }

        func switchLibrary() async throws -> AutomationLibraryLifecycleResult {
            let entry = try target(), id = entry.uuid
            if try isDryRun {
                return result(applied: false, dryRun: true, id: id, "Preview only. Set dryRun=false and confirm=true to activate this registered library.")
            }
            guard try parameters.boolean("confirm", default: false), id == activeID else {
                try await confirm("切换当前资料库需要 confirm=true，并由播放器在前台确认。", ["libraryID": .string(entry.id)], title: "切换当前资料库？",
                                  text: "要切换到“\(entry.displayName)”吗？当前播放会话将关闭并重新打开所选资料库。")
                let session = try await libraries.open(id!)
                return result(applied: true, confirmed: true, id: id, unavailable: await unavailableSources(of: session), "Library switched and activated.")
            }
            return result(applied: false, confirmed: true, id: id, "The requested library is already active.")
        }

        func rename() async throws -> AutomationLibraryLifecycleResult {
            let entry = try target(), name = try name()
            if try isDryRun {
                return result(applied: false, dryRun: true, id: entry.uuid,
                              "Preview only. The display name will change; library files and storage mode will remain unchanged.")
            }
            try await libraries.rename(entry.uuid!, to: name)
            return result(applied: true, id: entry.uuid, "Library renamed.")
        }

        func relocate() async throws -> AutomationLibraryLifecycleResult {
            let entry = try target(), parent = try path("parentPath")
            if try isDryRun {
                return result(applied: false, dryRun: true, id: entry.uuid, path: parent,
                              "Preview only. The App will ask for a destination parent folder and move the complete library there after confirm=true.")
            }
            try await confirm("移动资料库需要 confirm=true，并由播放器在前台确认。", ["libraryID": .string(entry.id)], title: "移动资料库？",
                              text: "要将“\(entry.displayName)”移动到新位置吗？移动后当前播放会话将重新打开。")
            return try await chosenFolder(parent, title: "选择新的资料库位置", prompt: "移到这里", creates: true) { url in
                let moved = try await libraries.relocate(entry.uuid!, to: url)
                return result(applied: true, confirmed: true, id: entry.uuid, path: moved.root.path,
                              moved.leftCopy ? "Library relocated, but the old copy remains at its previous location." : "Library relocated.")
            }
        }

        func remove() async throws -> AutomationLibraryLifecycleResult {
            let entry = try target()
            if try isDryRun {
                return result(applied: false, dryRun: true, id: entry.uuid,
                              "Preview only. The library folder will move to the macOS Trash; music kept in place is not touched.")
            }
            try await confirm("将资料库移到 macOS 废纸篓需要 confirm=true，并由播放器在前台确认。", ["libraryID": .string(entry.id)], title: "将资料库移到废纸篓？",
                              text: "要将“\(entry.displayName)”及其资料库数据移到 macOS 废纸篓吗？其他资料库会保留，并继续使用可用的资料库。")
            try await libraries.remove(entry.uuid!)
            return result(applied: true, confirmed: true, id: entry.uuid, path: entry.path,
                          "Library moved to the macOS Trash; the App selected the next active library.")
        }

        // MARK: Upgrading a library in the old JSON format

        private var migration: LibraryMigrationController { appSession.libraryUpgrade.migration }

        func migrationStatus(applied: Bool = false, dryRun: Bool = false, _ message: String? = nil) async -> AutomationLibraryMigrationResult {
            await libraries.findLegacyLibraries()
            let found = libraries.legacyLibraries.map {
                AutomationLibraryMigrationResult.Library(id: $0.id, displayName: $0.name, path: $0.root.path,
                                                         state: $0.isMigrated ? "finished" : $0.started == nil ? "required" : "unfinished")
            }
            let waiting = migration.waiting.count
            return AutomationLibraryMigrationResult(
                libraries: found, run: run(), applied: applied, dryRun: dryRun,
                message: message ?? (waiting == 0 ? "No library waits to be upgraded." : "\(waiting) library(ies) in the old JSON format can be upgraded with library.migration.start."))
        }

        private func run() -> AutomationLibraryMigrationResult.Run? {
            guard let library = migration.library else { return nil }
            var problems: [String] = [], space: MigrationAssessment.Space?
            let phase: String
            switch migration.phase {
            case .checking: phase = "checking"
            case .ready(let assessment):
                phase = "ready"
                space = assessment.space
                if assessment.compatibility != .compatible { problems.append("compatibility: \(assessment.compatibility)") }
                problems += assessment.blockers.map(\.code)
            case .running: phase = "running"
            case .stopping: phase = "stopping"
            case .opening: phase = "opening"
            case .paused: phase = "paused"
            case .failed(let failure):
                phase = "failed"
                if case .notVerified(let report) = failure { problems = report.failures } else { problems = [LibraryUpgradeText.failure(failure)] }
            case .finished: phase = "finished"
            }
            let progress = migration.progress
            return .init(libraryID: library.id, phase: phase, step: migration.isRunning ? String(describing: progress.step) : nil,
                         done: progress.done, total: progress.total, newPath: migration.plan?.finalPath,
                         requiredBytes: space?.requiredBytes, availableBytes: space?.availableBytes, problems: problems)
        }

        /// Shows the upgrade card and starts it there, so that the listener
        /// sees it and can stop it.
        func startMigration() async throws -> AutomationLibraryMigrationResult {
            await libraries.findLegacyLibraries()
            let id = try parameters.string("libraryID")
            if migration.isRunning { throw AutomationFailure(.conflict, "An upgrade is already running.", details: .object(["libraryID": .string(migration.library?.id ?? "")])) }
            let library = id.map { id in migration.waiting.first { $0.id.caseInsensitiveCompare(id) == .orderedSame } } ?? migration.waiting.first
            guard let library else { throw LibraryManagerError.notRegistered }
            let isPreview = try isDryRun
            if !isPreview {
                try await confirm("升级资料库需要 confirm=true，并由播放器在前台确认。", ["libraryID": .string(library.id)], title: "升级资料库？",
                                  text: "要升级“\(library.name)”吗？完成后会打开新的资料库，旧资料库保持原样。")
                appSession.libraryUpgrade.request(library)
            } else {
                migration.select(library)
            }
            while case .checking = migration.phase { try await Task.sleep(for: .milliseconds(50)) }
            guard case .ready(let assessment) = migration.phase else { return await migrationStatus("The upgrade changed meanwhile.") }
            if isPreview { return await migrationStatus(dryRun: true, "Preview only. Nothing was written; `run` holds the space needed and what stands in the way.") }
            guard assessment.canStart else {
                throw AutomationFailure(.conflict, "This library cannot be upgraded now.", details: .object(["problems": .array((run()?.problems ?? []).map { .string($0) })]))
            }
            migration.start()
            return await migrationStatus(applied: true, "The upgrade runs; follow it with library.migration.status.")
        }

        func migrationReport() async throws -> AutomationJSONValue {
            let id = try parameters.uuid("libraryID")
            let url: URL? = if let id {
                libraries.library(id).map { URL(fileURLWithPath: $0.path).appendingPathComponent(LibraryMigrationController.reportName) }
            } else {
                migration.reportURL ?? libraries.session?.context.rootURL.appendingPathComponent(LibraryMigrationController.reportName)
            }
            guard let url, let data = await LibraryManager.offMainValue({ try? Data(contentsOf: url) }) else {
                throw AutomationFailure(.invalidRequest, "There is no upgrade report for this library.")
            }
            return try AutomationWireCoding.decoder().decode(AutomationJSONValue.self, from: data)
        }
    }
}
