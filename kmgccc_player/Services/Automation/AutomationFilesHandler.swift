import AppKit
import Foundation
import MuciFoundation
import MuciLibraryStore
import MuciModels
import MuciPlayer
import PlayerAutomationProtocol

/// Songs' files on disk. Copies can be taken of any of them; only files
/// inside a source folder are renamed, moved or put in the Trash, and the
/// library follows them at once.
@MainActor
struct AutomationFilesHandler {
    private let fileWorker: AutomationFileWorker
    private let sessionAccess: AutomationSessionAccess

    init(appSession: AppSessionHost?, fileWorker: AutomationFileWorker = AutomationFileWorker()) {
        self.fileWorker = fileWorker
        sessionAccess = AutomationSessionAccess(appSession: appSession)
    }

    func handle(_ request: AutomationRequest) async -> AutomationResponse {
        await sessionAccess.respond(request) { call in
            switch request.method {
            case AutomationMethod.filesInspect: try await inspect(call)
            case AutomationMethod.filesReveal: try await reveal(call)
            case AutomationMethod.filesExport: try await export(call)
            case AutomationMethod.filesRename, AutomationMethod.filesMove: try await move(call)
            case AutomationMethod.filesRelocate: try await relocate(call)
            case AutomationMethod.filesDelete: try await delete(call)
            default: throw AutomationFailure(.methodNotFound, "Unsupported automation method: \(request.method).")
            }
        }
    }

    private nonisolated static func failure(_ track: TrackRecord, _ error: any Error) -> String { "\(track.id): \(error.localizedDescription)" }

    // MARK: Looking

    private func inspect(_ call: AutomationCall) async throws -> AutomationFileOperationResult {
        let tracks = try await call.records(call.parameters.uuidArray("trackIDs", required: true))
        let access = AutomationFileAccess(call.session)
        let files = try await offMain { tracks.map { access.summary($0) } }
        return AutomationFileOperationResult(operation: AutomationMethod.filesInspect, applied: false, dryRun: true, files: files,
                                             message: "Physical file state inspected; no file system mutation was applied.")
    }

    private func reveal(_ call: AutomationCall) async throws -> AutomationFileOperationResult {
        let ids = try call.parameters.uuidArray("trackIDs", required: true)
        guard ids.count <= 50 else { throw AutomationParameterError.outOfRange("trackIDs") }
        let tracks = try await call.records(ids), dryRun = try call.dryRun()
        let access = AutomationFileAccess(call.session)
        let (files, failures) = try await offMain {
            var files: [AutomationFileSummary] = [], failures: [String] = []
            for track in tracks {
                do { files.append(access.summary(track, url: try access.audioFile(of: track), exists: true)) } catch { failures.append(Self.failure(track, error)) }
            }
            return (files, failures)
        }
        if !dryRun, !files.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(files.map { URL(fileURLWithPath: $0.path) }) }
        return AutomationFileOperationResult(
            operation: AutomationMethod.filesReveal, applied: !dryRun && !files.isEmpty, dryRun: dryRun, affectedTrackIDs: files.map(\.trackID), files: files,
            failures: failures, message: dryRun ? "Preview only. Authorized existing files would be revealed in Finder." : "Authorized existing files were revealed in Finder.")
    }

    // MARK: Copies

    private nonisolated enum Part: String, CaseIterable, Sendable { case audio, lyrics, artwork, motion }

    /// What one song's export writes beside its audio, all under one name.
    private nonisolated struct Extras: Sendable {
        var files: [URL] = []
        var lyrics: [(ext: String, text: String)] = []
    }

    private nonisolated static func extras(_ track: TrackRecord, parts: Set<Part>, in store: LibraryStore) throws -> Extras {
        var extras = Extras()
        if parts.contains(.lyrics), let lyrics = try store.lyrics(track.id).first {
            let ext = switch lyrics.format {
            case .ttml: "ttml"
            case .lrc: "lrc"
            case .text: "txt"
            }
            extras.lyrics = [(ext, lyrics.text)]
        }
        if parts.contains(.artwork), let hash = track.artworkHash, let url = try store.artworkFileURL(hash: hash) { extras.files.append(url) }
        if parts.contains(.motion) {
            var links = try store.motionLinks(.track(track.id))
            if links.isEmpty, let album = track.albumID { links = try store.motionLinks(.album(album)) }
            for hash in links.compactMap(\.hash) { if let url = try store.motionFileURL(hash: hash) { extras.files.append(url) } }
        }
        return extras
    }

    private func export(_ call: AutomationCall) async throws -> AutomationFileOperationResult {
        let ids = try call.parameters.uuidArray("trackIDs", required: true)
        guard ids.count <= 500 else { throw AutomationParameterError.outOfRange("trackIDs") }
        let names = try call.parameters.array("include")
        let parts: Set<Part> = names.isEmpty ? [.audio] : try Set(names.map {
            guard case .string(let name) = $0, let part = Part(rawValue: name) else { throw AutomationParameterError.invalidValue("include") }
            return part
        })
        let tracks = try await call.records(ids), session = call.session
        guard let destination = await AutomationInteraction.requestExportDirectory()?.standardizedFileURL else { throw AutomationFailure.interactionCancelled }
        guard session.isOpen else { throw StoreLibrarySessionError.closed }
        let isScoped = destination.startAccessingSecurityScopedResource()
        defer { if isScoped { destination.stopAccessingSecurityScopedResource() } }
        guard AutomationFileAccess.isDirectory(destination) else { throw AutomationParameterError.invalidValue("destination folder") }
        guard !AutomationFileAccess.isAuthorized(destination, inside: session.context.rootURL) else {
            throw AutomationParameterError.invalidValue("destination folder inside active Library")
        }
        let access = AutomationFileAccess(session), fileWorker = fileWorker
        let (files, failures) = try await session.operations.run(as: .other) {
            var files: [AutomationFileSummary] = [], failures: [String] = []
            for track in tracks {
                guard !Task.isCancelled else { break }
                do {
                    let extras = try await session.read { try Self.extras(track, parts: parts, in: $0) }
                    let audio = parts.contains(.audio) ? try await offMain { try access.audioFile(of: track) } : nil
                    let stem = audio?.deletingPathExtension().lastPathComponent ?? (track.originalFileName as NSString).deletingPathExtension
                    let written = try await fileWorker.export(audio: audio, named: stem, files: extras.files, texts: extras.lyrics, to: destination)
                    files += written.map { access.summary(track, url: $0, exists: true) }
                } catch {
                    failures.append(Self.failure(track, error))
                }
            }
            return (files, failures)
        }
        var seen: Set<UUID> = []
        return AutomationFileOperationResult(
            operation: AutomationMethod.filesExport, applied: !files.isEmpty, dryRun: false, affectedTrackIDs: files.map(\.trackID).filter { seen.insert($0).inserted },
            files: files, failures: failures, message: "Files were copied to the App-authorized destination; Library originals were retained.")
    }

    // MARK: Moving

    private struct Plan {
        var track: TrackRecord
        var from: URL
        var destination: URL
    }

    /// Where automation may work without asking.
    private func isTrusted(_ urls: [URL], _ session: StoreLibrarySession) async -> Bool {
        guard let root = await session.trustedAudioRoot() else { return false }
        return urls.allSatisfy { AutomationFileAccess.isAuthorized($0, inside: root) }
    }

    private func requireInPlace(_ session: StoreLibrarySession) throws {
        guard !session.isManaged else { throw AutomationFileOperationError.referencedLibraryRequired }
    }

    private func plans(_ call: AutomationCall) async throws -> [Plan] {
        try requireInPlace(call.session)
        let operations = try call.parameters.objectArray("operations", required: true)
        func text(_ operation: [String: AutomationJSONValue], _ key: String) throws -> String {
            guard case .string(let value)? = operation[key] else { throw AutomationParameterError.missing("operations.\(key)") }
            return value.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func id(_ operation: [String: AutomationJSONValue], _ key: String) throws -> UUID {
            guard case .string(let value)? = operation[key], let id = UUID(uuidString: value) else { throw AutomationParameterError.invalidValue("operations.\(key)") }
            return id
        }
        let ids = try operations.map { try id($0, "trackID") }
        guard Set(ids).count == ids.count else { throw AutomationParameterError.invalidValue("operations.trackID") }
        let known = Dictionary(uniqueKeysWithValues: try await call.session.read { try $0.trackRecords(ids.map(\.uuidString)).value }.map { ($0.id, $0) })
        let access = AutomationFileAccess(call.session)
        var plans: [Plan] = [], taken: Set<String> = []
        for (operation, trackID) in zip(operations, ids) {
            guard let track = known[trackID.uuidString] else { throw AutomationFileOperationError.trackNotFound(trackID) }
            let from = try access.sourceFile(of: track).url
            let destination: URL
            if call.request.method == AutomationMethod.filesRename {
                destination = from.deletingLastPathComponent().appendingPathComponent(try Self.fileName(text(operation, "name"), like: from)).standardizedFileURL
            } else {
                let path = try text(operation, "relativePath"), root = try access.sourceFolder(id(operation, "sourceID"))
                guard TrackMediaLocator.isSafeRelativePath(path) else { throw AutomationFileOperationError.unsafeRelativePath(path) }
                destination = root.appendingPathComponent(path).standardizedFileURL
                guard AutomationFileAccess.isAuthorized(destination, inside: root) else { throw AutomationFileOperationError.unsafeRelativePath(path) }
            }
            guard from.path != destination.path else { throw AutomationFileOperationError.destinationIsCurrentFile(destination.path) }
            guard !FileManager.default.fileExists(atPath: destination.path) else { throw AutomationFileOperationError.destinationExists(destination.path) }
            guard taken.insert(destination.path).inserted else { throw AutomationFileOperationError.duplicateDestination }
            plans.append(Plan(track: track, from: from, destination: destination))
        }
        // Two songs of one file would move it twice.
        let sources = Set(plans.map(\.from.path))
        guard sources.count == plans.count, sources.isDisjoint(with: taken) else { throw AutomationFileOperationError.destinationOverlapsSelection }
        return plans
    }

    private static func fileName(_ name: String, like source: URL) throws -> String {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\\") else { throw AutomationFileOperationError.invalidFileName }
        return source.pathExtension.isEmpty || name.contains(".") ? name : "\(name).\(source.pathExtension)"
    }

    private func move(_ call: AutomationCall) async throws -> AutomationFileOperationResult {
        let method = call.request.method, session = call.session
        let plans = try await plans(call), ids = plans.map { AutomationLibraryQueries.uuid($0.track.id) }
        let access = AutomationFileAccess(session)
        guard try !call.dryRun() else {
            return AutomationFileOperationResult(operation: method, applied: false, dryRun: true, affectedTrackIDs: ids, files: plans.map { access.summary($0.track) },
                                                 message: "Preview only. Set dryRun=false to apply the planned file operation.")
        }
        let isTrusted = await isTrusted(plans.flatMap { [$0.from, $0.destination] }, session)
        if plans.count > 1, !isTrusted {
            try await call.confirmed(
                details: .object(["operation": .string(method), "fileCount": .number(Double(plans.count))]),
                title: method == AutomationMethod.filesRename ? "重命名多个音乐文件？" : "移动多个音乐文件？",
                text: "这会改变 \(plans.count) 个音乐文件在磁盘上的位置，资料库会记下新位置。")
        }
        let fileWorker = fileWorker
        let failures = try await session.operations.run(as: .other) {
            try await fileWorker.move(plans.map { AutomationFileWorker.Move(from: $0.from, destination: $0.destination) })
            var failures: [String] = []
            for plan in plans {
                do { try await session.sync?.follow(plan.track.id, to: plan.destination) } catch {
                    Log.error("[AutomationFiles] new place of \(plan.track.id) not recorded: \(error)", category: .library)
                    failures.append("\(plan.track.id): the file was moved; its new place will be recorded by the next Source scan")
                }
            }
            return failures
        }
        let now = Dictionary(uniqueKeysWithValues: try await call.records(ids).map { ($0.id, $0) })
        return AutomationFileOperationResult(
            operation: method, applied: true, dryRun: false, confirmed: plans.count > 1, affectedTrackIDs: ids,
            files: plans.map { access.summary(now[$0.track.id] ?? $0.track, url: $0.destination) }, failures: failures,
            message: "File operation applied; the Tracks play from their new locations.")
    }

    /// The file was moved or replaced outside the App: the song plays from
    /// where it is now.
    private func relocate(_ call: AutomationCall) async throws -> AutomationFileOperationResult {
        let method = call.request.method, session = call.session, parameters = call.parameters
        try requireInPlace(session)
        let id = try parameters.uuid("trackID", required: true)!, track = try await call.record(id)
        try call.expect(try parameters.string("expectedRevision"), is: AutomationRevision.token(track.revision))
        let path = AutomationInteraction.expandPath(try parameters.string("path", required: true)!.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !path.isEmpty, let sync = session.sync else { throw AutomationParameterError.invalidValue("path") }
        let access = AutomationFileAccess(session)
        if try call.dryRun() {
            return AutomationFileOperationResult(operation: method, applied: false, dryRun: true, affectedTrackIDs: [id], files: [access.summary(track)],
                                                 message: "Preview only. The Track would play from \(path); the App asks for access when it has none.")
        }
        let url = try await call.place(path, .file), plan = try await sync.relocation(of: track.id, to: url)
        if plan.foundCount == 0 {
            try await call.confirmed(details: .object(["trackID": .string(track.id), "path": .string(url.path), "sameRecording": .boolean(false)]),
                                     title: StoreSyncService.otherLengthTitle(url), text: StoreSyncService.otherLengthMessage)
        }
        try await sync.apply(plan)
        // Songs cut from one file move together.
        let affected = try await session.read { store in try store.trackRecords(try store.trackIDs(sharing: [track.assetID])).value }
        return AutomationFileOperationResult(
            operation: method, applied: true, dryRun: false, confirmed: plan.foundCount == 0, affectedTrackIDs: affected.map { AutomationLibraryQueries.uuid($0.id) },
            files: affected.map { access.summary($0, url: url) }, message: "The Track plays from its new file.")
    }

    // MARK: Trash

    private func delete(_ call: AutomationCall) async throws -> AutomationFileOperationResult {
        let session = call.session, method = AutomationMethod.filesDelete
        try requireInPlace(session)
        let tracks = try await call.records(call.parameters.uuidArray("trackIDs", required: true))
        let access = AutomationFileAccess(session)
        var files: [(track: TrackRecord, url: URL)] = [], paths: Set<String> = []
        for track in tracks {
            let url = try access.sourceFile(of: track).url
            if paths.insert(url.path).inserted { files.append((track, url)) }
        }
        // Songs cut from one file lose it together.
        let assets = files.map(\.track.assetID)
        let affected = try await session.read { store in try store.trackRecords(try store.trackIDs(sharing: assets)).value }
        func ids(_ tracks: [TrackRecord]) -> [UUID] { tracks.map { AutomationLibraryQueries.uuid($0.id) } }
        guard try !call.dryRun() else {
            return AutomationFileOperationResult(
                operation: method, applied: false, dryRun: true, affectedTrackIDs: ids(affected), files: files.map { access.summary($0.track) },
                message: "Preview only. Files will be moved to the macOS Trash after confirm=true and foreground confirmation. Tracks and Playlist membership will be preserved.")
        }
        let isTrusted = await isTrusted(files.map(\.url), session)
        if !isTrusted || affected.contains(where: { $0.segmentIndex != nil }) {
            let named = affected.prefix(20).map { "\($0.title)（\($0.artist)）" }.joined(separator: "\n") + (affected.count > 20 ? "\n……" : "")
            try await call.confirmed(
                details: .object(["operation": .string(method), "fileCount": .number(Double(files.count))]), title: "将音乐文件移到废纸篓？",
                text: "要将 \(files.count) 个音乐文件移到废纸篓吗？歌曲、元数据、播放记录和播放列表关系会保留。\n\n受影响的 \(affected.count) 首歌曲\n" + named)
        }
        let plans = files
        let (gone, failures) = try await session.operations.run(as: .other) {
            var gone: Set<String> = [], failures: [String] = []
            for (track, url) in plans {
                do {
                    try await LibraryManager.moveToTrash(url)
                    gone.insert(track.assetID)
                } catch {
                    failures.append(Self.failure(track, error))
                }
            }
            return (gone, failures)
        }
        var folders: [String: Set<String>] = [:]
        for place in files.filter({ gone.contains($0.track.assetID) }).flatMap(\.track.locations) {
            guard let source = place.sourceID, let path = place.relativePath else { continue }
            folders[source, default: []].insert((path as NSString).deletingLastPathComponent)
        }
        await session.sync?.look(in: folders)
        return AutomationFileOperationResult(
            operation: method, applied: !gone.isEmpty, dryRun: false, confirmed: true, affectedTrackIDs: ids(affected.filter { gone.contains($0.assetID) }),
            files: files.map { access.summary($0.track, url: $0.url, exists: gone.contains($0.track.assetID) ? false : nil) }, failures: failures,
            message: "Selected files were moved to the macOS Trash; their Tracks are marked missing and stay in the Library.")
    }
}
