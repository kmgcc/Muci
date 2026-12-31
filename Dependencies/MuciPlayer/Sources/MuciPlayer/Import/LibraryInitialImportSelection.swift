import Foundation
import MuciAudio
import UniformTypeIdentifiers

public nonisolated enum LibraryImportSourceEntryKind: String, Sendable {
    case directory
    case individualFiles
}

/// A user-facing grouping of the URLs selected in one import operation.
/// Directories remain separate entries; all individually selected files are
/// deliberately represented by one entry so the confirmation UI stays small.
public nonisolated struct LibraryImportSourceEntry: Identifiable, Hashable, Sendable {
    public let id: String
    public let kind: LibraryImportSourceEntryKind
    let urls: [URL]
    public let displayName: String

    public var detail: String {
        switch kind {
        case .directory:
            return urls.first?.path ?? ""
        case .individualFiles:
            return "\(urls.count) 首歌曲"
        }
    }

    public static func makeEntries(from urls: [URL]) -> [LibraryImportSourceEntry] {
        let uniqueURLs = urls.reduce(into: [URL]()) { result, url in
            let canonical = canonicalPath(url)
            guard !result.contains(where: { canonicalPath($0) == canonical }) else { return }
            result.append(url)
        }
        let directories = uniqueURLs.filter(isDirectory)
        let files = uniqueURLs.filter { !isDirectory($0) }

        var entries = directories.map {
            LibraryImportSourceEntry(
                kind: .directory,
                urls: [$0],
                displayName: $0.lastPathComponent.isEmpty ? $0.path : $0.lastPathComponent
            )
        }
        if !files.isEmpty {
            let firstName = files[0].deletingPathExtension().lastPathComponent
            let displayName: String
            if files.count == 1 {
                displayName = firstName.isEmpty ? "所选歌曲" : firstName
            } else {
                displayName = "\(firstName.isEmpty ? "所选歌曲" : firstName) 等歌曲"
            }
            entries.append(
                LibraryImportSourceEntry(
                    kind: .individualFiles,
                    urls: files,
                    displayName: displayName
                )
            )
        }
        return entries
    }

    public static func canonicalPath(_ url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    private static func isDirectory(_ url: URL) -> Bool {
        url.hasDirectoryPath
            || (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    }

    private init(kind: LibraryImportSourceEntryKind, urls: [URL], displayName: String) {
        self.kind = kind
        self.urls = urls
        self.displayName = displayName
        id = "\(kind.rawValue):\(urls.map(Self.canonicalPath).joined(separator: "\u{1F}"))"
    }
}

/// Owns the security scopes granted by the setup picker until the newly created
/// library has durably registered sources and committed its initial import.
@MainActor
public final class LibraryInitialImportSelection {
    /// What the pickers offer: audio files and folders.
    public static var contentTypes: [UTType] { AudioFormatSupport.openPanelContentTypes + [.folder] }

    public let urls: [URL]
    let createPlaylistsForDirectories: Bool
    let playlistSourceEntries: [LibraryImportSourceEntry]
    private let bookmarkResolver: any BookmarkResolving
    private var leases: [SecurityScopedResourceLease]

    /// A picker URL is usable when it has an active security scope or when
    /// the current (unsandboxed) process can read it directly. The latter
    /// keeps regular bookmarks and existing unsandboxed installations
    /// compatible while still rejecting a sandboxed selection that the
    /// resolver could not authorize.
    public var hasUsableAccess: Bool {
        !leases.isEmpty
            || urls.allSatisfy { FileManager.default.isReadableFile(atPath: $0.path) }
    }

    public init(
        urls: [URL],
        createPlaylistsForDirectories: Bool = false,
        playlistSourceEntries: [LibraryImportSourceEntry] = [],
        bookmarkResolver: any BookmarkResolving = SystemBookmarkResolver()
    ) {
        self.urls = urls
        self.bookmarkResolver = bookmarkResolver
        self.playlistSourceEntries = playlistSourceEntries
        self.createPlaylistsForDirectories = createPlaylistsForDirectories
            || playlistSourceEntries.contains { $0.kind == .directory }
        let groupedRoots = SecurityScopeAuthorization.groupedRoots(for: urls)
        var failedRoots: [URL] = []
        leases = groupedRoots.compactMap { root in
            guard bookmarkResolver.startAccessing(root) else {
                failedRoots.append(root)
                return nil
            }
            return SecurityScopedResourceLease {
                bookmarkResolver.stopAccessing(root)
            }
        }
        // A resolver may grant a file but reject its parent (for example a
        // stale picker URL). Preserve that rare fallback without making it
        // the normal path for multi-file drags.
        for url in urls where urls.count == 1 {
            let path = SecurityScopeAuthorization.canonicalPath(url)
            guard failedRoots.contains(where: { root in
                let rootPath = SecurityScopeAuthorization.canonicalPath(root)
                return path == rootPath || path.hasPrefix(rootPath + "/")
            }), bookmarkResolver.startAccessing(url) else { continue }
            leases.append(SecurityScopedResourceLease {
                bookmarkResolver.stopAccessing(url)
            })
        }
    }

    public func release() {
        let active = leases
        leases.removeAll()
        for lease in active { lease.release() }
    }

    /// Duplicate the selection's security-scope ownership for work that must
    /// continue after the setup panel releases its own picker leases.
    @MainActor
    public func retainedCopy() -> LibraryInitialImportSelection {
        LibraryInitialImportSelection(
            urls: urls,
            createPlaylistsForDirectories: createPlaylistsForDirectories,
            playlistSourceEntries: playlistSourceEntries,
            bookmarkResolver: bookmarkResolver
        )
    }

    deinit {
        for lease in leases { lease.release() }
    }
}
