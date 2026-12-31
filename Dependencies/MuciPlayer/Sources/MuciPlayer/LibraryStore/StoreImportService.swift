//
//  StoreImportService.swift
//  kmgccc_player
//
//  Importing into a library from the window: the chosen files and
//  folders, where the songs go, progress in the sidebar, and what could not
//  come in. One import at a time, owned by the session (design §9.5).
//

import AppKit
import Foundation
import MuciAudio
import MuciFoundation
import MuciInterface
import MuciLibraryStore
import MuciModels
import Observation
import Synchronization

@MainActor
@Observable
public final class StoreImportService {
    /// Where an import's songs go, fixed before the listener picks files.
    public struct Target: Sendable, Equatable {
        var playlistID: String?
        var override = StoreImportPreparer.Override()

        public nonisolated init(
            playlistID: String? = nil,
            override: StoreImportPreparer.Override = StoreImportPreparer.Override()
        ) {
            self.playlistID = playlistID
            self.override = override
        }
    }

    @ObservationIgnored private weak var session: StoreLibrarySession?
    @ObservationIgnored private(set) weak var uiState: UIStateViewModel?
    /// The new songs of the running import, as they are handed on.
    private var enriching: Task<[String], Never>?
    /// Songs waiting for approval to be split, by proposal.
    @ObservationIgnored private var splits: [UUID: PendingProgramSplit] = [:]
    @ObservationIgnored private var isReviewingSplits = false
    /// The import reading files now; the library's operations run in turn.
    @ObservationIgnored private var reading: Reading?
    static let stoppedNoticeKey = "library.import.stopped"

    private struct Reading {
        /// Where its files come from; nil: files outside any source.
        let sources: Set<String?>
        /// The source it brings files into.
        let filingSource: String?
        let withdrawn: WithdrawnSources
        let cancel: () -> Void
    }

    init(session: StoreLibrarySession, uiState: UIStateViewModel) {
        self.session = session
        self.uiState = uiState
    }

    // MARK: Choosing

    /// A playlist page takes the songs, an artist's or album's page
    /// names them, every other page only adds to the library.
    public func currentTarget() async -> Target {
        guard let session, uiState?.contentMode == .library, let selection = session.browse?.selection else { return Target() }
        switch selection {
        case .playlist(let id):
            return Target(playlistID: id)
        case .artist(let id):
            let name = try? await session.read { try $0.artistDetail(id).value?.name }
            return Target(override: .init(artist: name))
        case .album(let id):
            let title = try? await session.read { try $0.albumDetail(id).value?.title }
            return Target(override: .init(album: title))
        default:
            return Target()
        }
    }

    /// The toolbar, the menu and the empty library's button. `.setup`: the
    /// sources page, which adds what is chosen as a source.
    public func importFromPicker(origin: LibraryImportOrigin = .toolbar) async {
        let target = await currentTarget()
        guard let urls = await Self.pickFiles() else { return }
        await importFiles(urls, to: target, origin: origin)
    }

    public func importDropped(_ urls: [URL]) async {
        await importFiles(urls, to: await currentTarget(), origin: .windowDrop)
    }

    public static func pickFiles() async -> [URL]? {
        guard let window = NSApp.windowForDialogs else { return nil }
        let panel = NSOpenPanel()
        panel.title = "选择要导入的音乐文件"
        panel.message = "可选择音乐文件，或包含音乐文件的文件夹。"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = LibraryInitialImportSelection.contentTypes
        panel.resolvesAliases = true
        panel.treatsFilePackagesAsDirectories = false
        return await panel.beginSheetModal(for: window) == .OK ? panel.urls : nil
    }

    // MARK: Importing

    /// The first music of a library, or what the onboarding chose. Folders
    /// and groups of files that asked for a playlist get their own.
    public func importSelection(_ selection: LibraryInitialImportSelection) async {
        guard let session else { return }
        var rest = selection.urls
        for entry in selection.playlistSourceEntries {
            let name = entry.displayName
            guard let playlist = try? await session.write({ try await $0.createPlaylist(name: name) }) else { continue }
            let paths = Set(entry.urls.map(LibraryImportSourceEntry.canonicalPath))
            rest.removeAll { paths.contains(LibraryImportSourceEntry.canonicalPath($0)) }
            let isLast = entry == selection.playlistSourceEntries.last && rest.isEmpty
            let summary = await importFiles(entry.urls, to: Target(playlistID: playlist), origin: .setup, waitsForEnrichment: isLast)
            if summary?.playlistAdditions ?? 0 == 0 { _ = try? await session.write { try await $0.deletePlaylist(playlist) } }
            if summary == nil { return }
        }
        if !rest.isEmpty { await importFiles(rest, to: Target(), origin: .setup) }
    }

    @discardableResult
    public func importFiles(_ urls: [URL], to target: Target, origin: LibraryImportOrigin, waitsForEnrichment: Bool = true) async -> ImportSummary? {
        guard let session, let store = session.store, !urls.isEmpty, await settleMode(of: session) else { return nil }
        let isManaged = session.isManaged
        // Sources are followed where they are.
        let placement = origin == .setup ? .inPlace : await session.importPlacement()
        return await run(.importFiles, notice: "未能完成导入", origin: origin) { operations in
            let filing = try await self.filing(for: urls, placement: placement, isInteractive: true, store: store, session: session)
            let outcome = try await self.take(urls, to: target, filing: filing, isManaged: isManaged, isInteractive: true, store: store, session: session,
                                              operations: operations)
            self.report(outcome.summary, failures: outcome.failures, splits: outcome.splits, target: target, filing: filing, origin: origin)
            Self.recordFailures(outcome.allFailures, of: outcome.summary, in: operations)
            if waitsForEnrichment { await self.waitForEnrichment(operations) }
            return outcome.summary
        }
    }

    /// Asks how the library keeps local songs when the first ones come.
    /// False: the listener called it off.
    private func settleMode(of session: StoreLibrarySession) async -> Bool {
        guard session.mode == .undecided else { return true }
        let choices = MusicLibraryMode.choices
        guard let index = await uiState?.chooseAudioProgram(
            title: "选择音乐的存放方式", fileName: "用于这个资料库中的所有本地音乐，选定后保持不变", labels: choices.map(\.dialogDisplayTitle), selected: 0,
            actionTitle: "继续", systemImage: "folder") else { return false }
        do { try await session.chooseMode(choices[index]) } catch {
            Log.error("[StoreImport] library mode not saved: \(error)", category: .import)
            uiState?.showSidebarNotice("未能完成导入", style: .warning)
            return false
        }
        return true
    }

    /// Where these files go; nil leaves them in place.
    private func filing(for urls: [URL], placement: ImportFilePlacement, isInteractive: Bool, store: LibraryStore,
                        session: StoreLibrarySession) async throws -> StoreFilingTarget? {
        guard !session.isManaged, placement != .inPlace, try await StoreImportPlan.leavesSources(urls, in: store) else { return nil }
        return try await filingTarget(isMove: placement == .move, isInteractive: isInteractive, session: session)
    }

    /// "移到音乐文件夹": songs that play from outside the folder sources
    /// move into the folder that takes imports.
    public func moveToFolder(_ tracks: [UUID]) async {
        guard let session, let store = session.store, !session.isManaged, !tracks.isEmpty else { return }
        await run(.importFiles, notice: "未能移动歌曲", origin: .menu) { operations in
            let ids = tracks.map(\.uuidString)
            let subjects = try await session.read { try $0.filingSubjects(tracks: ids) }
            guard !subjects.isEmpty else {
                self.uiState?.showSidebarNotice("未找到可以移动的歌曲文件", style: .warning)
                throw CancellationError()
            }
            let filing = try await self.filingTarget(isMove: true, isInteractive: true, session: session)
            operations.recordCheckpoint("正在移动歌曲文件")
            let roots = subjects.map { subject in
                let url = subject.original ?? subject.file
                return ImportRoot(url: url, basePath: url.lastPathComponent)
            }
            var preparer = StoreImportPreparer(isManaged: false, questions: StoreImportQuestions(uiState: self.uiState, isInteractive: true))
            preparer.isFilingOnly = true
            let summary = try await self.read(roots, to: ImportDestination(isManual: true), with: &preparer, filing: filing, looksUp: false, store: store,
                                              operations: operations)
            self.report(summary, failures: [], splits: [], target: Target(), filing: filing, origin: .menu)
            Self.recordFailures(summary.failures.map { ImportInputFailure(url: $0.url, message: $0.message) }, of: summary, in: operations)
            return summary
        }
    }

    private struct Taken {
        var summary: ImportSummary
        var failures: [ImportInputFailure]
        var splits: [PendingProgramSplit]

        var allFailures: [ImportInputFailure] { failures + summary.failures.map { ImportInputFailure(url: $0.url, message: $0.message) } }
    }

    /// What the job says about files that did not come in.
    static func recordFailures(_ failures: [ImportInputFailure], of summary: ImportSummary, in operations: LibraryOperationCoordinator) {
        for failure in failures.prefix(50) { operations.recordPartialFailure("\(failure.url.path): \(failure.message)") }
        guard let error = summary.stoppedBy else { return }
        // Files prepared after the last saved batch did not come in.
        let done = summary.imported + summary.duplicates
        operations.recordProgress(completedCount: done, totalCount: max(summary.scanned, done))
        operations.recordPartialFailure("Import stopped, the remaining files were not looked at: \(error)")
    }

    /// Reads chosen files and folders into the library.
    private func take(_ urls: [URL], to target: Target, filing: StoreFilingTarget?, isManaged: Bool, isInteractive: Bool, looksUp: Bool = true, store: LibraryStore,
                      session: StoreLibrarySession, operations: LibraryOperationCoordinator) async throws -> Taken {
        operations.recordCheckpoint("正在扫描所选文件和文件夹中的音频文件")
        uiState?.dismissSidebarNotice(key: Self.stoppedNoticeKey)
        let plan = try await StoreImportPlan.make(urls, in: store, isManaged: isManaged, filing: filing?.folder)
        let activeNewSources = plan.newSources.filter { !session.isRemovingSource($0.id) }
        session.openSources(activeNewSources.map { ($0.id, $0.url) }, closing: plan.mergedSources)
        let activeRoots = plan.roots.filter { root in
            guard let sourceID = root.sourceID else { return true }
            return !session.isRemovingSource(sourceID)
        }
        guard !activeRoots.isEmpty else {
            return Taken(summary: ImportSummary(), failures: plan.failures, splits: [])
        }

        let questions = StoreImportQuestions(uiState: uiState, isInteractive: isInteractive)
        var preparer = StoreImportPreparer(isManaged: isManaged, questions: questions)
        preparer.override = target.override
        preparer.chosenSheets = plan.sheets
        let destination = ImportDestination(playlistID: target.playlistID, boundFolders: target.playlistID == nil ? [] : plan.folders, isManual: true)
        do {
            let summary = try await read(activeRoots, to: destination, with: &preparer, filing: filing, leaving: plan.filedFolders, looksUp: looksUp,
                                         store: store, operations: operations)
            await dropUnused(plan, summary: summary, in: store, session: session)
            return Taken(summary: summary, failures: plan.failures, splits: preparer.splits.all)
        } catch {
            await dropUnused(plan, summary: nil, in: store, session: session)
            throw error
        }
    }

    /// What an import nobody watches brought in.
    struct UnattendedResult {
        var summary: ImportSummary
        var failures: [ImportInputFailure]
        var newTrackIDs: [String]
    }

    /// A client's import, inside the job that answers for it: nothing is
    /// asked, and looking songs up is the job's own step.
    func importUnattended(_ urls: [URL], playlistID: String?, placement: ImportFilePlacement, looksUp: Bool) async throws -> UnattendedResult {
        guard let session, let store = session.store else { throw StoreLibrarySessionError.closed }
        guard session.mode != .undecided else { throw StoreLibrarySessionError.modeUndecided }
        let target = Target(playlistID: playlistID)
        let filing = try await filing(for: urls, placement: placement, isInteractive: false, store: store, session: session)
        let outcome = try await take(urls, to: target, filing: filing, isManaged: session.isManaged, isInteractive: false, looksUp: looksUp, store: store, session: session,
                                     operations: session.operations)
        report(outcome.summary, failures: outcome.failures, splits: outcome.splits, target: target, filing: filing, origin: .automation)
        return UnattendedResult(summary: outcome.summary, failures: outcome.allFailures, newTrackIDs: await enriching?.value ?? [])
    }

    /// New files the file sync found. Nothing is asked; what could not come
    /// in shows in the import report.
    func importFound(_ files: [ScannedFile], operations: LibraryOperationCoordinator) async throws -> ImportSummary {
        guard let session, let store = session.store else { throw StoreLibrarySessionError.closed }
        return try await operations.run(as: .sourceScan) {
            operations.recordCheckpoint("正在导入来源中的新歌曲")
            let preparer = StoreImportPreparer(isManaged: false, questions: StoreImportQuestions(uiState: self.uiState, isInteractive: false))
            let summary = try await self.read(ListedFiles(files), from: Set(files.map(\.sourceID)), count: files.count,
                                              to: ImportDestination(isManual: false), with: preparer, store: store, operations: operations)
            self.record(summary, failures: [], splits: preparer.splits.all, origin: .sourceMonitor)
            return summary
        }
    }

    /// Known songs a look at a source found beside a new CUE sheet: the
    /// sidebar offers the split, as after choosing the file again. Returns
    /// how many splits wait.
    func offerSplits(_ candidates: [(file: ScannedFile, match: ImportMatch)]) async -> Int {
        let preparer = StoreImportPreparer(isManaged: false, questions: StoreImportQuestions(uiState: uiState, isInteractive: false))
        for (file, match) in candidates {
            guard !Task.isCancelled else { return 0 }
            do { try await preparer.offerSplit(of: file, match: match) } catch {
                Log.info("[StoreImport] no split offered for \(file.url.lastPathComponent): \(error)", category: .import)
            }
        }
        let found = preparer.splits.all
        for split in found { splits[split.proposal.id] = split }
        uiState?.recordAudioProgramProposals(found.map(\.proposal))
        return found.count
    }

    /// Takes a source out; its songs leave the library and the files stay.
    public func removeSource(_ id: String) async {
        do {
            try await session?.removeSource(id)
        } catch {
            Log.error("[StoreImport] source not removed: \(error)", category: .library)
            uiState?.showSidebarNotice("未能移除来源", style: .warning)
        }
    }

    /// The running import takes nothing more from a source that is being
    /// removed, and ends when it reads nothing else.
    func stopReading(_ source: String) {
        guard let reading else { return }
        guard reading.filingSource != source else { reading.cancel(); return }
        guard reading.sources.contains(source) else { return }
        reading.withdrawn.insert(source)
        if reading.sources.allSatisfy({ source in source.map { reading.withdrawn.contains($0) } ?? false }) { reading.cancel() }
    }

    /// What the window still shows of a removed source: files that did not
    /// come in, offered splits and its notice.
    func forget(source id: String, at path: String?) {
        guard let uiState else { return }
        if let path, !path.isEmpty { uiState.removeLibraryImportFailures(at: path) }
        let gone = Set(splits.values.filter { $0.files.contains { $0.sourceID == id } }.map(\.proposal.id))
        if !gone.isEmpty {
            for split in gone { splits[split] = nil }
            uiState.pendingAudioExpansions.removeAll { gone.contains($0.id) }
            if uiState.pendingAudioExpansions.isEmpty { uiState.dismissSidebarNotice(tag: .audioPrograms) }
        }
        if let notice = UUID(uuidString: id) { uiState.dismissSidebarNotice(sourceID: notice) }
    }

    /// Leaves a folder of a source out, or takes it back in and looks for
    /// its songs.
    public func setExcluded(_ isExcluded: Bool, folder: String, of source: SourceRow) async {
        guard let session else { return }
        var paths = Set(source.excludedPaths)
        if isExcluded { paths.insert(folder) } else { paths.remove(folder) }
        do {
            _ = try await session.write { [paths] in try await $0.setExcludedPaths(source.id, paths) }
        } catch {
            Log.error("[StoreImport] exclusion not saved: \(error)", category: .library)
            uiState?.showSidebarNotice(isExcluded ? "未能排除这个文件夹" : "未能取消排除这个文件夹", style: .warning)
            return
        }
        if !isExcluded { await session.sync?.scan(source.id, folder: folder) }
    }

    /// `leaving`: chosen folders a move empties.
    private func read(_ roots: [ImportRoot], to destination: ImportDestination, with preparer: inout StoreImportPreparer, filing: StoreFilingTarget? = nil,
                      leaving: [URL] = [], looksUp: Bool = true, store: LibraryStore, operations: LibraryOperationCoordinator) async throws -> ImportSummary {
        func files() -> DirectoryBatchSequence {
            let generated = GeneratedAudioFilter()
            return DirectoryBatchSequence(roots: roots, extensions: AudioFormatSupport.importableExtensions.subtracting(["cue"]),
                                          skips: { generated.isGenerated($0) })
        }
        let counting = files(), sources = Set(roots.map(\.sourceID))
        guard let filing else {
            return try await read(files(), from: sources, count: nil, counting: { try? await counting.count() }, to: destination,
                                  with: preparer, looksUp: looksUp, store: store, operations: operations)
        }
        let desk = StoreFilingDesk(target: filing, sheets: preparer.sheets, chosenSheets: preparer.chosenSheets, chosenFolders: leaving)
        preparer.filing = desk
        // Counted ahead: a move takes the files away while it goes on.
        let count = try await Task.detached(priority: .userInitiated) { try await counting.count() }.value
        do {
            var summary = try await read(files(), from: sources, count: count, to: destination, with: preparer, filingSource: filing.folder.sourceID,
                                         looksUp: looksUp, store: store, operations: operations)
            summary.keptOriginals += await desk.finish(in: store)
            return summary
        } catch {
            _ = await desk.finish(in: store)
            throw error
        }
    }

    /// `count`: known ahead; otherwise `counting` walks the folders beside
    /// the import for the progress bar.
    private func read<Files: AsyncSequence & Sendable>(
        _ files: Files, from sources: Set<String?>, count: Int?, counting: @escaping @Sendable () async -> Int? = { nil }, to destination: ImportDestination,
        with preparer: StoreImportPreparer, filingSource: String? = nil, looksUp: Bool = true, store: LibraryStore, operations: LibraryOperationCoordinator
    ) async throws -> ImportSummary where Files.Element == [ScannedFile] {
        let progress = ImportProgress()
        progress.setTotal(count)
        let reporter = Task {
            let counted = Task.detached(priority: .utility) { count == nil ? await counting() : count }
            let total = Task { progress.setTotal(await counted.value) }
            defer { counted.cancel(); total.cancel() }
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let (done, total) = progress.change() else { continue }
                operations.recordProgress(completedCount: done, totalCount: total)
                operations.recordCheckpoint(total.map { "已处理 \(done) / \($0) 个文件" } ?? "已处理 \(done) 个文件")
            }
        }
        defer {
            reporter.cancel()
            preparer.questions.finish()
        }
        var options = ImportOptions()
        options.queuesEnrichment = looksUp
        let (batches, added) = AsyncStream<[String]>.makeStream()
        let enrichment = looksUp ? session?.work?.enrichment : nil
        enriching = Task {
            var all: [String] = []
            for await ids in batches where !ids.isEmpty {
                await enrichment?.imported(ids)
                all += ids
            }
            return all
        }
        let withdrawn = WithdrawnSources()
        let remaining = files.map { (batch: [ScannedFile]) -> [ScannedFile] in batch.filter { file in file.sourceID.map { !withdrawn.contains($0) } ?? true } }
        // Dismissing a question ends this import, not the caller.
        let importing = Task { [options] in
            defer { added.finish() }
            return try await store.importFiles(from: remaining, to: destination, preparer: preparer, options: options,
                                               onFileFinished: { _ in progress.advance() }, onBatchCommitted: { added.yield($0.insertedTrackIDs) })
        }
        preparer.questions.onDismiss = { importing.cancel() }
        reading = Reading(sources: sources, filingSource: filingSource, withdrawn: withdrawn, cancel: { importing.cancel() })
        defer { reading = nil }
        do {
            let summary = try await withTaskCancellationHandler { try await importing.value } onCancel: { importing.cancel() }
            if let error = summary.stoppedBy { session?.noteStorageFailure(error) }
            return summary
        } catch {
            session?.noteStorageFailure(error)
            throw error
        }
    }

    /// Unless it may go on in the background, the import ends when its new
    /// songs have their lyrics, covers and details.
    private func waitForEnrichment(_ operations: LibraryOperationCoordinator) async {
        guard !AppSettings.shared.deferImportEnrichment, let enriching, let enrichment = session?.work?.enrichment else { return }
        let ids = await enriching.value
        guard !ids.isEmpty else { return }
        operations.recordCheckpoint("正在补全信息")
        _ = await enrichment.wait(for: ids)
    }

    /// One library operation, with its failure shown.
    @discardableResult
    private func run(_ kind: LibraryTaskKind, notice: String, origin: LibraryImportOrigin,
                     _ body: @escaping @MainActor (LibraryOperationCoordinator) async throws -> ImportSummary) async -> ImportSummary? {
        guard let session else { return nil }
        let operations = session.operations
        do {
            return try await operations.run(as: kind) { try await body(operations) }
        } catch is CancellationError {
            return nil
        } catch let error as StoreFilingError {
            uiState?.showSidebarNotice(error.localizedDescription, style: .warning)
        } catch is LibraryOperationError {
            uiState?.showSidebarNotice("资料库已切换或已关闭，本次导入已取消", style: .warning)
        } catch CommandError.notFound {
            uiState?.showSidebarNotice("目标播放列表已不存在，导入已取消", style: .warning)
        } catch {
            Log.error("[StoreImport] \(notice): \(error)", category: .import)
            uiState?.showSidebarNotice(notice, style: .warning)
        }
        return nil
    }

    /// Sources recorded for files that did not come in. A folder some songs
    /// came from stays, however the import ended.
    private func dropUnused(_ plan: StoreImportPlan, summary: ImportSummary?, in store: LibraryStore, session: StoreLibrarySession) async {
        let files = plan.newSources.filter { !$0.isFolder }.map(\.id)
        // Out of a cancelled import, whose writes would not run.
        await Task {
            do {
                try await store.removeEmptyFileSources(files)
                if summary?.isComplete != true, plan.mergedSources.isEmpty {
                    for id in try store.sourcesWithoutSongs(plan.newSources.filter(\.isFolder).map(\.id)) { try await store.removeSource(id) }
                }
                let left = Set(try store.sources().value.map(\.id))
                session.openSources([], closing: plan.newSources.map(\.id).filter { !left.contains($0) })
            } catch {
                Log.warning("[StoreImport] unused sources kept: \(error)", category: .import)
            }
        }.value
    }

    // MARK: Results

    private func report(_ summary: ImportSummary, failures: [ImportInputFailure], splits: [PendingProgramSplit], target: Target, filing: StoreFilingTarget?,
                        origin: LibraryImportOrigin) {
        record(summary, failures: failures, splits: splits, origin: origin)
        guard let uiState else { return }
        // Chosen files are not looked at again by themselves: this stays until
        // it is closed or the next import starts.
        let done = summary.newTracks > 0 || summary.filedTracks == 0 ? "已导入 \(summary.newTracks) 首" : "已存放 \(summary.filedTracks) 首"
        if let filing, let error = summary.stoppedBy as? FilingError {
            uiState.showSidebarNotice(error == .insufficientSpace ? "“\(filing.name)”所在磁盘空间不足，其余歌曲尚未存入" : "“\(filing.name)”无法写入，其余歌曲尚未存入",
                                      detail: "\(done)。" + (error == .insufficientSpace ? "腾出空间后可继续。" : "恢复连接或写入权限后可继续。"),
                                      style: .warning, isSticky: true, noticeKey: Self.stoppedNoticeKey)
        } else if let error = summary.stoppedBy, LibraryStoreError.isOutOfSpace(error) {
            uiState.dismissSidebarNotice(key: StoreLibrarySession.storageNoticeKey)
            uiState.showSidebarNotice("磁盘空间不足，导入已停止", detail: "已导入 \(summary.newTracks) 首。腾出空间后，请重新导入其余歌曲。",
                                      style: .warning, isSticky: true, noticeKey: Self.stoppedNoticeKey)
        }
        if summary.isComplete { reportComplete(summary, failures: failures, splits: splits, target: target, filing: filing, in: uiState) }
        if let filing, summary.keptOriginals > 0 {
            uiState.showSidebarNotice("\(summary.keptOriginals) 个原文件仍在原处", detail: "歌曲已存入“\(filing.name)”，原文件未能移到废纸篓。", style: .warning)
        }
    }

    private func reportComplete(_ summary: ImportSummary, failures: [ImportInputFailure], splits: [PendingProgramSplit], target: Target,
                                filing: StoreFilingTarget?, in uiState: UIStateViewModel) {
        if summary.newTracks > 0 {
            uiState.showSidebarNotice("已导入 \(summary.newTracks) 首歌曲")
        } else if let filing, summary.filedTracks > 0 {
            uiState.showSidebarNotice("已将 \(summary.filedTracks) 首歌曲\(filing.isMove ? "移到" : "存到")“\(filing.name)”")
        } else if summary.playlistAdditions > 0 {
            uiState.showSidebarNotice("已添加 \(summary.playlistAdditions) 首歌曲")
        } else if summary.failed + failures.count > 0 || !splits.isEmpty {
            return
        } else if summary.duplicates > 0 {
            uiState.showSidebarNotice(target.playlistID == nil ? "所选歌曲已在资料库中" : "歌曲已在播放列表中")
        } else {
            uiState.showSidebarNotice("所选内容中没有可导入的音乐", style: .warning)
        }
    }

    private func record(_ summary: ImportSummary, failures: [ImportInputFailure], splits: [PendingProgramSplit], origin: LibraryImportOrigin) {
        Log.info("[StoreImport] job=\(summary.jobID) scanned=\(summary.scanned) new=\(summary.newTracks) known=\(summary.duplicates) "
                 + "skipped=\(summary.skipped) failed=\(summary.failed) cancelled=\(summary.wasCancelled)"
                 + (summary.stoppedBy.map { " stopped by \($0)" } ?? ""), category: .import)
        uiState?.recordLibraryImportFailures(failures + summary.failures.map { ImportInputFailure(url: $0.url, message: $0.message) }, origin: origin)
        for split in splits { self.splits[split.proposal.id] = split }
        uiState?.recordAudioProgramProposals(splits.map(\.proposal))
    }

    // MARK: Splitting known songs

    /// The sidebar's "查看分轨": shows the tracks and applies them when the
    /// listener agrees.
    public func reviewSplits(_ proposals: [AudioProgramExpansionProposal]) async {
        guard let uiState, !isReviewingSplits else { return }
        isReviewingSplits = true
        defer { isReviewingSplits = false }
        let pending = proposals.compactMap { splits[$0.id] }
        guard !pending.isEmpty else { return }
        var lines: [String] = []
        for split in pending {
            lines.append(split.proposal.sourceURL.lastPathComponent)
            for track in split.tracks {
                let seconds = Int(track.selection.duration)
                let duration = String(format: "%d:%02d", seconds / 60, seconds % 60)
                lines.append("\(track.selection.trackNumber). \(track.title) — \(track.artist)（\(duration)）")
            }
        }
        guard await uiState.chooseAudioProgram(title: "分轨预览", fileName: "喜欢状态和播放次数随原来的歌曲保留在相同的分轨上",
                                               labels: [], selected: 0, trackTitles: lines, actionTitle: "应用分轨") != nil else { return }
        await applySplits(pending)
    }

    private func applySplits(_ pending: [PendingProgramSplit]) async {
        guard let session, let store = session.store else { return }
        let isManaged = session.isManaged
        let summary = await run(.importFiles, notice: "未能应用分轨", origin: .toolbar) { operations in
            var preparer = StoreImportPreparer(isManaged: isManaged, questions: StoreImportQuestions(uiState: self.uiState, isInteractive: true))
            preparer.approvedSplits = pending.reduce(into: []) { $0.formUnion($1.assetIDs) }
            preparer.chosenSheets = pending.reduce(into: [:]) { $0.merge($1.sheets) { first, _ in first } }
            let roots = pending.flatMap(\.files).map { ImportRoot(url: $0.url, sourceID: $0.sourceID, basePath: $0.relativePath) }
            return try await self.read(roots, to: ImportDestination(isManual: true), with: &preparer, store: store, operations: operations)
        }
        guard let summary, summary.isComplete, let uiState else { return }
        uiState.recordLibraryImportFailures(summary.failures.map { ImportInputFailure(url: $0.url, message: $0.message) }, origin: .toolbar)
        guard summary.failed == 0 else { return }
        let done = Set(pending.map(\.proposal.id))
        for id in done { splits[id] = nil }
        uiState.pendingAudioExpansions.removeAll { done.contains($0.id) }
        if uiState.pendingAudioExpansions.isEmpty { uiState.dismissSidebarNotice(tag: .audioPrograms) }
        uiState.showSidebarNotice("已整理 \(summary.newTracks) 首歌曲")
    }
}

extension NSApplication {
    /// The window a panel or question of the library belongs to, also while
    /// another app is in front.
    var windowForDialogs: NSWindow? { keyWindow ?? mainWindow ?? windows.first { $0.isVisible && $0.canBecomeMain } }
}

/// Sources taken out while an import reads them.
private nonisolated final class WithdrawnSources: Sendable {
    private let ids = Mutex<Set<String>>([])

    func insert(_ id: String) { ids.withLock { _ = $0.insert(id) } }
    func contains(_ id: String) -> Bool { ids.withLock { $0.contains(id) } }
}

/// Files done, from any thread; read a few times a second for the sidebar.
private nonisolated final class ImportProgress: Sendable {
    private let state = Mutex((done: 0, total: Int?.none, shown: -1))

    func advance() { state.withLock { $0.done += 1 } }
    func setTotal(_ total: Int?) { state.withLock { $0.total = total; $0.shown = -1 } }

    func change() -> (Int, Int?)? {
        state.withLock { state in
            guard state.done != state.shown else { return nil }
            state.shown = state.done
            return (state.done, state.total.map { max($0, state.done) })
        }
    }
}
