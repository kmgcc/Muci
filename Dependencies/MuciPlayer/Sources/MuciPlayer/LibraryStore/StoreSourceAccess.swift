//
//  StoreSourceAccess.swift
//  kmgccc_player
//
//  Where the sources of an in-place library are now (design §17). Roots
//  are resolved when the library opens and when a disk comes or goes, and
//  held open so playback and the file sync can read below them.
//

import Foundation
import MuciLibraryStore

nonisolated struct StoreSourceAccess: Sendable {
    public enum State: Sendable {
        /// `bookmark`: made again, because the old one was stale or did not
        /// lead here.
        case reachable(URL, bookmark: Data?)
        case offline
        case denied
    }

    var roots: [UUID: AuthorizedSourceRoot] = [:]
    var states: [String: State] = [:]

    /// Resolves bookmarks; a slow volume can make this wait, so it runs off
    /// the main thread.
    static func resolve(_ sources: [SyncSource], resolver: any BookmarkResolving = SystemBookmarkResolver()) -> StoreSourceAccess {
        var access = StoreSourceAccess()
        for source in sources {
            let state = locate(source, resolver: resolver)
            access.states[source.id] = state
            guard case .reachable(let url, _) = state, let id = UUID(uuidString: source.id) else { continue }
            let lease = resolver.startAccessing(url) ? SecurityScopedResourceLease { resolver.stopAccessing(url) } : .none
            access.roots[id] = AuthorizedSourceRoot(url: url, scopeOwner: lease)
        }
        return access
    }

    /// By bookmark, then by the last known path, then below the disk with
    /// the source's UUID under its present name.
    private static func locate(_ source: SyncSource, resolver: any BookmarkResolving) -> State {
        var candidates: [(url: URL, isStale: Bool)] = []
        if let bookmark = source.bookmark, let resolved = try? resolver.resolve(bookmark) { candidates.append(resolved) }
        if let path = source.path {
            let url = URL(fileURLWithPath: path, isDirectory: source.isFolder)
            candidates.append((url, true))
            if let moved = onRenamedVolume(url, uuid: source.volumeUUID) { candidates.append((moved, true)) }
        }
        var wasDenied = false
        for (url, isStale) in candidates where !url.pathComponents.contains(".Trash") && !url.pathComponents.contains(".Trashes") {
            if source.isFolder {
                do { _ = try FileManager.default.contentsOfDirectory(atPath: url.path) } catch {
                    let error = error as NSError
                    if error.domain == NSCocoaErrorDomain, error.code == NSFileReadNoPermissionError { wasDenied = true }
                    continue
                }
            } else if !FileManager.default.isReadableFile(atPath: url.path) {
                continue
            }
            return .reachable(url, bookmark: isStale ? try? resolver.refreshBookmark(for: url) : nil)
        }
        return wasDenied ? .denied : .offline
    }

    private static func onRenamedVolume(_ url: URL, uuid: String?) -> URL? {
        let parts = url.pathComponents
        guard let uuid, parts.count > 3, parts[1] == "Volumes" else { return nil }
        let volume = (FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeUUIDStringKey]) ?? []).first {
            (try? $0.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString) == uuid
        }
        return volume.map { parts.dropFirst(3).reduce($0) { $0.appendingPathComponent($1) } }
    }
}
