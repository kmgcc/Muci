//
//  StoreFilingChoice.swift
//  kmgccc_player
//
//  The folder an in-place library brings songs into: what the settings say,
//  and what is asked when they do not say enough.
//

import AppKit
import Foundation
import MuciLibraryStore
import MuciModels

/// Why an import that should bring its files somewhere did not begin.
nonisolated enum StoreFilingError: LocalizedError {
    case notChosen
    case unavailable(String)

    var errorDescription: String? {
        switch self {
        case .notChosen: "尚未选择导入歌曲的存放位置"
        case .unavailable(let name): "“\(name)”暂时无法写入，请检查磁盘连接和写入权限"
        }
    }
}

/// What importing and deleting songs do with their files.
public nonisolated struct StoreFilePreferences: Equatable, Sendable {
    public var importPlacement = ImportFilePlacement.inPlace
    /// The source imported songs go to.
    public var importFolderID: String?
    public var deletePolicy = ReferencedTrackDeletePolicy.onlyLibrary

    public init(
        importPlacement: ImportFilePlacement = ImportFilePlacement.inPlace,
        importFolderID: String? = nil,
        deletePolicy: ReferencedTrackDeletePolicy = ReferencedTrackDeletePolicy.onlyLibrary
    ) {
        self.importPlacement = importPlacement
        self.importFolderID = importFolderID
        self.deletePolicy = deletePolicy
    }

    public static let dependency = ChangeDependency(collections: [.sources, .settings])

    public static func read(_ store: LibraryStore) throws -> Snapshot<Self> {
        let seq = try store.changeSeq()
        return Snapshot(value: Self(importPlacement: try StoreLibrarySession.importPlacement(in: store),
                                    importFolderID: try StoreLibrarySession.importFolder(in: store)?.id,
                                    deletePolicy: try StoreLibrarySession.deletePolicy(in: store)), seq: seq)
    }
}

extension StoreLibrarySession {
    public nonisolated static let importPlacementKey = "importFilePlacement"
    public nonisolated static let importFolderKey = "importFolderSourceID"

    /// What importing does with the chosen files. Read when an import is
    /// asked for, so a change made while it waits is for the next one.
    public func importPlacement() async -> ImportFilePlacement {
        (try? await read { try Self.importPlacement(in: $0) }) ?? .inPlace
    }

    nonisolated static func importPlacement(in store: LibraryStore) throws -> ImportFilePlacement {
        guard case .text(let value)? = try store.setting(importPlacementKey) else { return .inPlace }
        return ImportFilePlacement(rawValue: value) ?? .inPlace
    }

    /// Keeps the folder shown with the choice too, so that adding another
    /// source later does not unsettle it.
    public func setImportPlacement(_ placement: ImportFilePlacement) async throws {
        if placement != .inPlace, let folder = try await importFolder() { try await setImportFolder(folder.id) }
        _ = try await write { try await $0.setSetting(Self.importPlacementKey, .text(placement.rawValue)) }
    }

    /// The folder source that takes the files: the chosen one while it is a
    /// source, else the only one there is.
    public func importFolder() async throws -> SourceRow? {
        try await read { try Self.importFolder(in: $0) }
    }

    nonisolated static func importFolder(in store: LibraryStore) throws -> SourceRow? {
        let folders = try store.sources().value.filter { $0.kind == .directory }
        if case .text(let id)? = try store.setting(importFolderKey), let chosen = folders.first(where: { $0.id == id }) { return chosen }
        return folders.count == 1 ? folders[0] : nil
    }

    public func setImportFolder(_ sourceID: String) async throws {
        _ = try await write { try await $0.setSetting(Self.importFolderKey, .text(sourceID)) }
    }
}

extension StoreImportService {
    /// Where the files go, asked for when it is not settled.
    func filingTarget(isMove: Bool, isInteractive: Bool, session: StoreLibrarySession) async throws -> StoreFilingTarget {
        var folder = try await session.importFolder()
        if folder == nil {
            guard isInteractive else { throw StoreFilingError.notChosen }
            folder = try await askForFolder(session)
        }
        guard let folder else { throw CancellationError() }
        guard let root = session.sourceURL(folder.id), await LibraryManager.offMainValue({ LibraryStore.isWritableFolder(root) }) else {
            throw StoreFilingError.unavailable(folder.displayName)
        }
        return StoreFilingTarget(folder: FilingFolder(sourceID: folder.id, root: root), name: folder.displayName, isMove: isMove)
    }

    private func askForFolder(_ session: StoreLibrarySession) async throws -> SourceRow? {
        let folders = try await session.read { try $0.sources().value.filter { $0.kind == .directory } }
        guard !folders.isEmpty else { return try await addFolder(to: session) }
        guard let uiState else { return nil }
        let names = Dictionary(grouping: folders, by: \.displayName)
        let labels = folders.map { names[$0.displayName]?.count == 1 ? $0.displayName : ($0.lastKnownPath as NSString).abbreviatingWithTildeInPath }
        guard let index = await uiState.chooseAudioProgram(title: "选择存放位置", fileName: "歌曲会放进选中的音乐来源", labels: labels, selected: 0,
                                                           actionTitle: "选择", systemImage: "folder") else { return nil }
        try await session.setImportFolder(folders[index].id)
        return folders[index]
    }

    /// Lets the listener pick a folder on disk, which becomes a source and
    /// takes imported songs from now on. Nil when none was picked.
    public func addFolder(to session: StoreLibrarySession) async throws -> SourceRow? {
        guard let store = session.store, let window = NSApp.windowForDialogs else { return nil }
        let panel = NSOpenPanel()
        panel.title = "选择存放位置"
        panel.message = "选择存放歌曲的文件夹，它会成为音乐来源。"
        panel.prompt = "选择"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        guard await panel.beginSheetModal(for: window) == .OK, let url = panel.url?.standardizedFileURL else { return nil }
        let plan = try await StoreImportPlan.make([url], in: store, isManaged: false)
        session.openSources(plan.newSources.map { ($0.id, $0.url) }, closing: plan.mergedSources)
        guard let place = plan.folders.first else { return nil }
        let source = try await session.read { try $0.sources().value.first { $0.id == place.sourceID } }
        guard let source, place.path.isEmpty else {
            uiState?.showSidebarNotice("“\(url.lastPathComponent)”在来源“\(source?.displayName ?? "")”之中", detail: "请选择这个来源，或来源之外的文件夹。",
                                       style: .warning)
            return nil
        }
        try await session.setImportFolder(source.id)
        // What is in the folder already comes in after this.
        if !plan.newSources.isEmpty { session.track(Task { [weak session] in await session?.sync?.scan(source.id) }) }
        return source
    }
}
