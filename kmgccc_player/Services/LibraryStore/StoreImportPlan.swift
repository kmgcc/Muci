//
//  StoreImportPlan.swift
//  kmgccc_player
//
//  What the listener chose, as the folders and files an import reads. For
//  an in-place library it also records the sources: a folder becomes one, a
//  file outside every folder source becomes its own (design §12.3).
//

import Foundation
import MuciLibraryStore

nonisolated struct StoreImportPlan: Sendable {
    var roots: [ImportRoot] = []
    /// The chosen folders, for a playlist to follow.
    var folders: [ImportDestination.Folder] = []
    /// CUE sheets chosen by hand, by the audio file they name.
    var sheets: [String: URL] = [:]
    /// Sources recorded for this import, with the place to read them at.
    var newSources: [(id: String, url: URL, isFolder: Bool)] = []
    /// Folder sources now part of a wider one.
    var mergedSources: [String] = []
    var failures: [ImportInputFailure] = []

    @concurrent
    static func make(_ urls: [URL], in store: LibraryStore, isManaged: Bool) async throws -> StoreImportPlan {
        var plan = StoreImportPlan()
        var chosen: [(url: URL, isFolder: Bool)] = []
        var seen: Set<String> = []
        func choose(_ url: URL) {
            let url = url.standardizedFileURL
            guard seen.insert(LibraryImportSourceEntry.canonicalPath(url)).inserted else { return }
            let isFolder = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            chosen.append((url, isFolder))
        }
        for url in urls {
            guard url.pathExtension.lowercased() == "cue" else { choose(url); continue }
            do {
                let audio = try AudioProgramResolver.referencedAudioURLs(in: url)
                for file in audio { plan.sheets[file.path] = url; choose(file) }
            } catch {
                plan.failures.append(ImportInputFailure(url: url, message: error.localizedDescription))
            }
        }
        guard !isManaged else {
            plan.roots = chosen.map { ImportRoot(url: $0.url) }
            return plan
        }

        // Wider folders first: one inside another needs no source of its own.
        for (url, _) in chosen.filter(\.isFolder).sorted(by: { $0.url.path.count < $1.url.path.count }) {
            if case .inside = try store.sourceOverlap(path: url.path) { continue }
            let inner: [String] = if case .contains(let ids) = try store.sourceOverlap(path: url.path) { ids } else { [] }
            let id = try await store.addSource(input(.directory, url))
            if !inner.isEmpty { try await store.mergeSources(inner, into: id) }
            plan.newSources.append((id, url, true))
            plan.mergedSources += inner
        }

        let sources = try store.sources().value
        let folderSources = sources.filter { $0.kind == .directory }
        var fileSources = Dictionary(sources.filter { $0.kind == .file }.map { ($0.lastKnownPath, $0.id) }) { first, _ in first }
        var newFiles: [(id: String, input: SourceInput)] = []
        for (url, isFolder) in chosen {
            if let (source, path) = place(url, in: folderSources) {
                var excluded = Set(source.excludedPaths)
                if isFolder {
                    // Choosing a folder again takes it, and what holds it, back in.
                    let back = excluded.filter { path == $0 || path.hasPrefix($0 + "/") }
                    if !back.isEmpty {
                        excluded.subtract(back)
                        try await store.setExcludedPaths(source.id, excluded)
                    }
                    plan.folders.append(.init(sourceID: source.id, path: path))
                }
                plan.roots.append(ImportRoot(url: url, sourceID: source.id, basePath: path, excludedPaths: isFolder ? excluded : []))
            } else {
                let id: String
                if let known = fileSources[url.path] { id = known } else {
                    id = UUID().uuidString
                    fileSources[url.path] = id
                    newFiles.append((id, input(.file, url)))
                    plan.newSources.append((id, url, false))
                }
                // As v1 stores it: a file source's path is the file's name.
                plan.roots.append(ImportRoot(url: url, sourceID: id, basePath: url.lastPathComponent))
            }
        }
        try await store.addSources(newFiles)
        return plan
    }

    /// The folder source `url` lies in, and its path there.
    private static func place(_ url: URL, in sources: [SourceRow]) -> (source: SourceRow, path: String)? {
        for source in sources {
            let root = source.lastKnownPath.hasSuffix("/") ? String(source.lastKnownPath.dropLast()) : source.lastKnownPath
            if url.path == root { return (source, "") }
            if url.path.hasPrefix(root + "/") { return (source, String(url.path.dropFirst(root.count + 1))) }
        }
        return nil
    }

    private static func input(_ kind: SourceInput.Kind, _ url: URL) -> SourceInput {
        SourceInput(kind: kind, displayName: url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent,
                    bookmark: try? SystemBookmarkResolver().refreshBookmark(for: url), path: url.path,
                    volumeUUID: (try? url.resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString)
    }
}
