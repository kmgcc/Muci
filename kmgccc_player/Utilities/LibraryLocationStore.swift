import Foundation

/// The registry owns existing paths. These locations are used for adoption and creation.
nonisolated enum LibraryLocationStore {
    private static var musicDirectory: URL {
        let directory = FileManager.default.urls(for: .musicDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        guard DevelopmentIdentity.isActive else { return directory }
        return directory.appendingPathComponent(DevelopmentIdentity.musicDirectoryName, isDirectory: true)
    }

    static var defaultLibraryRootURL: URL {
        #if DEBUG
        if let root = DebugLibraryIsolation.rootURL { return root.appendingPathComponent("Library", isDirectory: true) }
        #endif
        return musicDirectory.appendingPathComponent(LibraryPaths.rootDirectoryName, isDirectory: true)
    }

    static var factoryDefaultRootURLs: [URL] {
        #if DEBUG
        if DebugLibraryIsolation.rootURL != nil { return [defaultLibraryRootURL] }
        #endif
        return [
            musicDirectory.appendingPathComponent(LibraryPaths.legacyRootDirectoryName, isDirectory: true),
            defaultLibraryRootURL
        ]
    }

    static func existingFactoryDefaultRoot(in candidates: [URL]) -> URL? {
        let existing = candidates.filter { FileManager.default.fileExists(atPath: $0.path) }
        return existing.first {
            (try? MusicLibraryManifest.read(from: LibraryPaths(rootURL: $0).manifestURL)) != nil
        } ?? existing.first
    }

    /// Nothing is at `url`, or only an empty directory.
    static func isVacant(_ url: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return true }
        return (try? FileManager.default.contentsOfDirectory(atPath: url.path))?.isEmpty == true
    }

    /// The first library takes the default root when it is stored in the
    /// default location, so a later reinstall finds and adopts it.
    static func usesFactoryDefaultRoot(
        forFirstLibraryIn parentURL: URL,
        defaultRootURL: URL = LibraryLocationStore.defaultLibraryRootURL
    ) -> Bool {
        parentURL.standardizedFileURL.path
            == defaultRootURL.deletingLastPathComponent().standardizedFileURL.path
            && isVacant(defaultRootURL)
    }
}
