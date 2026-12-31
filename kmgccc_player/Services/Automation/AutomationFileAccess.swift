import Foundation
import MuciLibraryStore
import MuciModels
import MuciPlayer
import PlayerAutomationProtocol

/// Where songs' files are, for the methods that read or change them.
nonisolated struct AutomationFileAccess: Sendable {
    let libraryRoot: URL
    /// Every source that can be reached now.
    let sourceRoots: [String: URL]

    @MainActor
    init(_ session: StoreLibrarySession) {
        libraryRoot = session.context.rootURL.standardizedFileURL
        sourceRoots = (session.playback?.sourceRoots.snapshot() ?? [:]).reduce(into: [:]) { $0[$1.key.uuidString] = $1.value.url.standardizedFileURL }
    }

    /// The file a song plays from, reachable or as last seen.
    func url(of track: TrackRecord) -> URL? {
        for place in track.locations {
            if let path = place.managedPath {
                guard TrackMediaLocator.isSafeRelativePath(path) else { continue }
                return libraryRoot.appendingPathComponent("Media/" + path).standardizedFileURL
            }
            if let source = place.sourceID, let root = sourceRoots[source] {
                guard let path = place.relativePath, !path.isEmpty else { return root }
                if TrackMediaLocator.isSafeRelativePath(path) { return root.appendingPathComponent(path).standardizedFileURL }
            }
        }
        return track.locations.compactMap(\.lastKnownPath).first { $0.hasPrefix("/") }.map { URL(fileURLWithPath: $0).standardizedFileURL }
    }

    /// The song's file, which must be there.
    func audioFile(of track: TrackRecord) throws -> URL {
        guard let url = url(of: track), FileManager.default.fileExists(atPath: url.path) else {
            throw AutomationParameterError.invalidValue("audio file unavailable")
        }
        return url
    }

    /// A song's file inside a source folder: the only files clients may
    /// rename, move or delete.
    func sourceFile(of track: TrackRecord) throws -> (url: URL, sourceIDs: Set<UUID>) {
        let id = AutomationLibraryQueries.uuid(track.id)
        guard track.locations.contains(where: { $0.managedPath == nil }) else { throw AutomationFileOperationError.referencedFileRequired(id) }
        let sources = Set(track.locations.compactMap { $0.sourceID.flatMap(UUID.init(uuidString:)) })
        guard !sources.isEmpty else { throw AutomationFileOperationError.noSourceMembership(id) }
        for place in track.locations {
            guard let source = place.sourceID, let root = sourceRoots[source], Self.isDirectory(root), let path = place.relativePath,
                  TrackMediaLocator.isSafeRelativePath(path) else { continue }
            let url = root.appendingPathComponent(path).standardizedFileURL
            guard Self.isAuthorized(url, inside: root), FileManager.default.fileExists(atPath: url.path), !Self.isDirectory(url) else { continue }
            return (url, sources)
        }
        throw AutomationFileOperationError.fileUnavailable(id)
    }

    func sourceFolder(_ sourceID: UUID) throws -> URL {
        guard let root = sourceRoots[sourceID.uuidString] else { throw AutomationFileOperationError.sourceNotAuthorized(sourceID) }
        guard Self.isDirectory(root) else { throw AutomationFileOperationError.sourceMustBeDirectory(sourceID) }
        return root
    }

    func summary(_ track: TrackRecord, url: URL? = nil, exists: Bool? = nil) -> AutomationFileSummary {
        let path = (url ?? self.url(of: track))?.path ?? track.path
        let memberships = AutomationLibraryQueries.memberships(track)
        return AutomationFileSummary(
            trackID: AutomationLibraryQueries.uuid(track.id), path: path, exists: exists ?? FileManager.default.fileExists(atPath: path),
            availability: track.availability, sourceIDs: memberships.map(\.source), relativePaths: memberships.map(\.path))
    }

    static func isDirectory(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? url.hasDirectoryPath
    }

    static func isAuthorized(_ candidate: URL, inside root: URL) -> Bool {
        let candidate = candidate.standardizedFileURL, root = root.standardizedFileURL
        guard candidate.path == root.path || candidate.path.hasPrefix(root.path + "/") else { return false }
        // The nearest folder that exists is resolved too, so a symlinked
        // folder cannot lead a new file out of the source.
        var ancestor = candidate
        while !FileManager.default.fileExists(atPath: ancestor.path), ancestor.path != ancestor.deletingLastPathComponent().path { ancestor.deleteLastPathComponent() }
        let canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL.path
        let canonical = ancestor.resolvingSymlinksInPath().standardizedFileURL.path
        return canonical == canonicalRoot || canonical.hasPrefix(canonicalRoot + "/")
    }
}
