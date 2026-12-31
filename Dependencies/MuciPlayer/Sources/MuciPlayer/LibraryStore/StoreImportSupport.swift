//
//  StoreImportSupport.swift
//  kmgccc_player
//
//  What importing into a library needs around each file: the CUE sheets
//  of a folder, audio the app made itself, questions for the listener, and
//  songs waiting for approval before they are split into tracks.
//

import Foundation
import MuciAudio
import MuciFoundation
import MuciLibraryStore
import Synchronization

/// Which CUE sheets name an audio file. Reads a folder's sheets once, not
/// once per song in it.
nonisolated final class CueSheetIndex: Sendable {
    private struct Sheet { let url: URL; let audio: Set<String> }
    private let folders = Mutex<[String: [Sheet]]>([:])
    private static let folderLimit = 32

    func sheets(for audio: URL) -> [URL] {
        let audio = audio.standardizedFileURL, folder = audio.deletingLastPathComponent()
        let known = folders.withLock { $0[folder.path] }
        let sheets = known ?? Self.read(folder)
        if known == nil {
            folders.withLock {
                if $0.count >= Self.folderLimit { $0.removeAll(keepingCapacity: true) }
                $0[folder.path] = sheets
            }
        }
        return sheets.filter { $0.audio.contains(audio.path) }.map(\.url)
    }

    /// Its sheets are read again.
    func forget(folder: URL) { folders.withLock { $0[folder.standardizedFileURL.path] = nil } }

    private static func read(_ folder: URL) -> [Sheet] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension.lowercased() == "cue" }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            .compactMap { cue in
                AudioProgramResolver.namedAudio(inSheetAt: cue).map { Sheet(url: cue, audio: Set($0.map(\.path))) }
            }
    }
}

/// Audio a folder scan passes over: what the app extracted from a movie or
/// converted from an NCM file. The original stands for it.
nonisolated final class GeneratedAudioFilter: Sendable {
    /// The last folder's conversion marker; a scan goes folder by folder.
    private let marker = Mutex<(folder: String, file: NCMGeneratedOutputMarkerFile?)>(("", nil))

    func isGenerated(_ url: URL) -> Bool {
        if VideoMusicImporter.isGeneratedAudio(url) { return true }
        guard ["mp3", "flac"].contains(url.pathExtension.lowercased()) else { return false }
        let folder = url.deletingLastPathComponent()
        let records = marker.withLock { cached in
            if cached.folder != folder.path { cached = (folder.path, try? NCMGeneratedOutputMarkerStore.load(in: folder)) }
            return cached.file?.records ?? []
        }
        guard !records.isEmpty, let fingerprint = try? ReferencedFileIdentityProvider().fingerprint(for: url) else { return false }
        return records.contains { record in
            URL(fileURLWithPath: record.outputPath).lastPathComponent == url.lastPathComponent
                && record.outputFingerprint.isUnchanged(from: fingerprint)
        }
    }
}

/// A file the library plays whole (or with other bounds) that now reads as
/// separate tracks. Nothing changes until the listener approves.
nonisolated struct PendingProgramSplit: Sendable {
    var proposal: AudioProgramExpansionProposal
    var files: [ScannedFile]
    var assetIDs: Set<String>
    var tracks: [AudioProgramTrack]
    /// The sheet to read each file with, by path.
    var sheets: [String: URL]
}

nonisolated final class ProgramSplitCollector: Sendable {
    private let splits = Mutex<[UUID: PendingProgramSplit]>([:])

    /// Files of one sheet make one proposal.
    func add(_ file: ScannedFile, match: ImportMatch, tracks: [AudioProgramTrack], sheet: URL?) {
        guard let group = tracks.first?.selection.groupID else { return }
        let old = match.trackIDs.compactMap(UUID.init(uuidString:))
        splits.withLock { splits in
            var split = splits[group] ?? PendingProgramSplit(
                proposal: AudioProgramExpansionProposal(id: group, sourceURL: sheet ?? file.url, oldTrackIDs: [], trackCount: 0),
                files: [], assetIDs: [], tracks: [], sheets: [:])
            split.files.append(file)
            split.assetIDs.insert(match.assetID)
            split.tracks = (split.tracks + tracks).sorted { $0.selection.trackNumber < $1.selection.trackNumber }
            if let sheet { split.sheets[file.url.standardizedFileURL.path] = sheet }
            split.proposal = AudioProgramExpansionProposal(
                id: group, sourceURL: split.proposal.sourceURL, oldTrackIDs: split.proposal.oldTrackIDs + old, trackCount: split.tracks.count)
            splits[group] = split
        }
    }

    var all: [PendingProgramSplit] { splits.withLock { Array($0.values) } }
}

/// What an import asks the listener. A scan nobody started has no answers:
/// its questions fail the file instead.
@MainActor
final class StoreImportQuestions {
    private weak var uiState: UIStateViewModel?
    private let isInteractive: Bool
    private let authorizer = NCMParentDirectoryPanelAuthorizer()
    /// Folders asked about in this import, the refused ones included: one
    /// answer holds for every file in the folder.
    private var folders: [String: NCMParentDirectoryAuthorization?] = [:]
    /// Leaving a question unanswered ends the import.
    var onDismiss: () -> Void = {}

    init(uiState: UIStateViewModel?, isInteractive: Bool) {
        self.uiState = uiState
        self.isInteractive = isInteractive
    }

    func chooseSheet(for file: URL, among sheets: [URL]) async throws -> URL {
        guard isInteractive, let uiState else { throw StoreImportError.severalSheets }
        guard let index = await uiState.chooseAudioProgram(
            title: "选择 CUE 分轨描述", fileName: file.lastPathComponent, labels: sheets.map(\.lastPathComponent), selected: 0) else {
            onDismiss()
            throw CancellationError()
        }
        return sheets[index]
    }

    /// The SACD area to import; nil leaves the choice to the decoder.
    func chooseArea(for file: URL, among areas: [Int]) async throws -> Int? {
        guard isInteractive, let uiState else { return nil }
        guard let index = await uiState.chooseAudioProgram(
            title: "选择 SACD 音频区域", fileName: file.lastPathComponent, labels: areas.map { $0 == 0 ? "立体声" : "多声道" }, selected: 0) else {
            onDismiss()
            throw CancellationError()
        }
        return areas[index]
    }

    /// The folder beside `file`, ready for writing. One the app can already
    /// write needs no panel.
    func writableFolder(of file: URL) async throws -> URL {
        let folder = file.deletingLastPathComponent()
        if FileManager.default.isWritableFile(atPath: folder.path) { return folder }
        guard isInteractive else { throw NCMConversionError.parentAuthorizationDenied }
        if let known = folders[folder.path] {
            guard let known else { throw NCMConversionError.parentAuthorizationDenied }
            return known.directoryURL
        }
        do {
            let granted = try await authorizer.authorizeParentDirectory(of: file)
            folders[folder.path] = .some(granted)
            return granted.directoryURL
        } catch {
            folders[folder.path] = .some(nil)
            throw error
        }
    }

    func finish() {
        for case let granted? in folders.values where granted.releasesLease { granted.lease.release() }
        folders.removeAll()
    }
}

nonisolated enum StoreImportError: LocalizedError {
    case severalSheets
    case notCopied
    case notFiled
    case nameTaken(String)
    case sheetElsewhere

    var errorDescription: String? {
        switch self {
        case .severalSheets: "发现多份 CUE，请手动选择分轨描述"
        case .notCopied: "文件未能完整复制到资料库"
        case .notFiled: "文件未能存入音乐文件夹"
        case .nameTaken(let name): "音乐文件夹中已有同名的“\(name)”"
        case .sheetElsewhere: "CUE 与音频分处两个文件夹，请放在一起后再导入"
        }
    }
}

// MARK: - NCM

/// Decrypts NCM files next to the original for an in-place library. The
/// output lives in `NCM 转换` beside it, marked so scans pass it over and a
/// folder moved to another library brings its conversions along.
nonisolated enum StoreNCMConversion {
    struct Output: Sendable {
        var url: URL
        var format: NCMFormat
        var metadata: NCMMetadata
        var cover: Data?
        /// Set when this import wrote the file and must confirm or undo it.
        var operationID: String?
    }

    static let folderName = "NCM 转换"
    /// Choosing a free name, moving the file there and writing the folder's
    /// marker happen one at a time.
    private static let publishing = Mutex(())

    static func convert(_ source: URL, beside folder: URL, in store: LibraryStore) async throws -> Output {
        let fingerprint = try ReferencedFileIdentityProvider().fingerprint(for: source)
        let outputFolder = folder.appendingPathComponent(folderName, isDirectory: true)
        // An unreadable marker stays for repair instead of being replaced.
        do { _ = try NCMGeneratedOutputMarkerStore.load(in: outputFolder) } catch {
            throw LibraryMetadataReadError(fileURL: outputFolder.appendingPathComponent(NCMGeneratedOutputMarkerStore.fileName),
                                           reason: error.localizedDescription)
        }
        if let existing = existingOutput(of: source, fingerprint: fingerprint, in: outputFolder) {
            try publishing.withLock { _ in try mark(existing, source: source, fingerprint: fingerprint, in: outputFolder) }
            return existing
        }

        let staging = folder.appendingPathComponent(".kmgccc-ncm-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        let converted = try await NCMConverter().convert(from: source, outputDir: staging, fetchCover: true, progressHandler: nil)
        try Task.checkCancellation()
        try validate(converted.audioFileURL)
        let handle = try FileHandle(forWritingTo: converted.audioFileURL)
        try handle.synchronize()
        try handle.close()

        return try publishing.withLock { _ in
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: outputFolder.path, isDirectory: &isDirectory) {
                guard isDirectory.boolValue else { throw NCMConversionError.outputConflict(folderName) }
            } else {
                try FileManager.default.createDirectory(at: outputFolder, withIntermediateDirectories: true)
            }
            let target = try freeURL(for: fileName(source: source, metadata: converted.metadata, format: converted.format),
                                     fingerprint: fingerprint, in: outputFolder)
            let operation = try store.beginNCMOutput(to: target)
            guard renamex_np(converted.audioFileURL.path, target.path, UInt32(RENAME_EXCL)) == 0 else {
                let taken = errno == EEXIST
                // The file there is not ours: only the intent goes.
                try? store.finishOperation(operation)
                throw taken ? NCMConversionError.outputConflict(target.lastPathComponent) : .atomicPublishFailed
            }
            let output = Output(url: target, format: converted.format, metadata: converted.metadata, cover: converted.coverData, operationID: operation)
            do {
                try store.markNCMOutputWritten(operation, at: target)
                try mark(output, source: source, fingerprint: fingerprint, in: outputFolder)
            } catch {
                store.abandonNCMOutput(operation)
                throw error
            }
            return output
        }
    }

    /// The v1 association of an NCM file with its output.
    static func association(source: URL, output: URL) -> String? {
        let identity = ReferencedFileIdentityProvider()
        let association = NCMConversionAssociation(
            operationID: UUID(), sourceIdentity: (try? identity.fingerprint(for: source))?.identity, sourcePath: source.path,
            outputIdentity: (try? identity.fingerprint(for: output))?.identity, outputPath: output.path)
        return (try? JSONEncoder().encode(association)).map { String(decoding: $0, as: UTF8.self) }
    }

    /// An output that is already there: the marked one, else one with the
    /// expected name from before markers existed. Reads only the header.
    private static func existingOutput(of source: URL, fingerprint: ReferencedFileFingerprint, in folder: URL) -> Output? {
        if let marked = NCMGeneratedOutputMarkerStore.reusableRecord(for: source, sourceFingerprint: fingerprint, in: folder),
           (try? validate(marked.outputURL)) != nil {
            return Output(url: marked.outputURL, format: marked.record.format, metadata: marked.record.metadata)
        }
        guard FileManager.default.fileExists(atPath: folder.path), let header = try? NCMConverter().inspectMetadata(from: source) else { return nil }
        for format in [header.format, header.format == .mp3 ? .flac : .mp3] {
            let candidate = folder.appendingPathComponent(fileName(source: source, metadata: header.metadata, format: format))
            guard FileManager.default.fileExists(atPath: candidate.path) else { continue }
            if let record = NCMGeneratedOutputMarkerStore.record(forOutputPath: candidate),
               !record.sourceFingerprint.isUnchanged(from: fingerprint) { continue }
            guard (try? validate(candidate)) != nil else { continue }
            return Output(url: candidate, format: format, metadata: header.metadata)
        }
        return nil
    }

    private static func mark(_ output: Output, source: URL, fingerprint: ReferencedFileFingerprint, in folder: URL) throws {
        let now = Date()
        try NCMGeneratedOutputMarkerStore.upsert(NCMGeneratedOutputRecord(
            operationID: UUID(), sourcePath: source.path, sourceFingerprint: fingerprint, outputPath: output.url.path,
            outputFingerprint: try ReferencedFileIdentityProvider().fingerprint(for: output.url), format: output.format,
            metadata: output.metadata, createdAt: now, updatedAt: now), in: folder)
    }

    /// The same for an output that was moved with its original. `record`:
    /// what its old folder's marker said.
    static func mark(_ output: URL, madeFrom source: URL, like record: NCMGeneratedOutputRecord?) throws {
        let metadata = try record?.metadata ?? NCMConverter().inspectMetadata(from: source).metadata
        let fingerprint = try ReferencedFileIdentityProvider().fingerprint(for: source)
        let format = record?.format ?? (output.pathExtension.lowercased() == "flac" ? .flac : .mp3)
        try publishing.withLock { _ in
            try mark(Output(url: output, format: format, metadata: metadata), source: source, fingerprint: fingerprint, in: output.deletingLastPathComponent())
        }
    }

    /// `name`, or `name (2)`… when it is taken. A damaged output of this
    /// very file is replaced; any other file stays.
    private static func freeURL(for name: String, fingerprint: ReferencedFileFingerprint, in folder: URL) throws -> URL {
        let wanted = folder.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: wanted.path) else { return wanted }
        if let record = NCMGeneratedOutputMarkerStore.record(forOutputPath: wanted),
           record.sourceFingerprint.isUnchanged(from: fingerprint) {
            try FileManager.default.removeItem(at: wanted)
            return wanted
        }
        let stem = wanted.deletingPathExtension().lastPathComponent
        for suffix in 2...1000 {
            let candidate = folder.appendingPathComponent("\(stem) (\(suffix)).\(wanted.pathExtension)")
            if !FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        }
        throw NCMConversionError.outputConflict(name)
    }

    private static func fileName(source: URL, metadata: NCMMetadata, format: NCMFormat) -> String {
        let title = metadata.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = title.isEmpty ? source.deletingPathExtension().lastPathComponent : title
        let safe = String(String.UnicodeScalarView(base.unicodeScalars.map { scalar in
            scalar == "/" || scalar == ":" || CharacterSet.controlCharacters.contains(scalar) ? "_" : scalar
        })).trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(safe.prefix(180)).\(format.rawValue)"
    }

    static func validate(_ url: URL) throws {
        do { _ = try AudioDecoderFactory.probe(url) } catch { throw NCMConversionError.invalidOutput }
    }
}

nonisolated struct LibraryMetadataReadError: Error, LocalizedError, Sendable {
    let fileURL: URL
    let reason: String
    let additionalFiles: [URL]

    init(fileURL: URL, reason: String, additionalFiles: [URL] = []) {
        self.fileURL = fileURL
        self.reason = reason
        self.additionalFiles = additionalFiles
    }

    var errorDescription: String? {
        let allFiles = [fileURL] + additionalFiles
        let files = allFiles.prefix(5).map(\.path).joined(separator: "\n")
        let remainder = allFiles.count > 5 ? "\n另有 \(allFiles.count - 5) 个文件" : ""
        return "资料库文件无法读取或格式不兼容：\n\(files)\(remainder)\n请检查访问权限或从备份恢复。"
    }
}
